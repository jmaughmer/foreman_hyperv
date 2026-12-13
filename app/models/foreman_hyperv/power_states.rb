# frozen_string_literal: true

module ForemanHyperv
  # The Hosts-page power-status window (every mode): ONE fleet read
  # populates a short snapshot every status lookup answers from, single-flight
  # coalesced per resource. The read's shape follows the mode: the SCVMM
  # control plane answers the fleet in one read; a stand-alone node answers
  # its own machines in one read (Get-VM covers the whole host); a cluster
  # fans one read out per node, so 50 hosts cost one read per node, never one
  # read per host. The lookup is TRI-STATE — the window either knows the
  # machine, knows it is absent, or could not read; the stand-in answers
  # accordingly and NEVER falls through to a live per-VM read storm.
  # Power mutations invalidate immediately: Foreman calls vm.start / vm.stop
  # on the fog model directly, bypassing the resource's save surface.
  module PowerStates
    # The snapshot's lifetime, the age past which a read is refreshed in the
    # background, the cold poll's cadence and ceiling, the invalidation mark's
    # lifetime, and the single-flight lock's ceiling.
    POWER_STATES_TTL = 60.seconds
    POWER_STATES_FRESH_WINDOW = 15.seconds
    POWER_STATES_POLL_INTERVAL = 0.2
    POWER_STATES_POLL_CEILING = 2.5
    POWER_STATES_INVALIDATION_TTL = 120.seconds
    POWER_STATES_LOCK_TTL = 60.seconds

    # The tri-state lookup: [:known, state] from a fresh window, [:missing,
    # nil] when the fresh window proves the machine absent, [:unavailable,
    # nil] when a cold or invalidated window could not answer in time.
    def power_state_lookup(uuid)
      key = uuid.to_s.downcase
      snapshot = power_states_snapshot
      return power_states_cold(key) if snapshot.nil?

      age = Time.now.utc.to_f - snapshot[:started_at].to_f
      power_states_refresh_async if age >= POWER_STATES_FRESH_WINDOW
      snapshot[:rows].key?(key) ? [:known, snapshot[:rows][key]] : [:missing, nil]
    end

    # A power mutation (or a create/destroy) just landed: the snapshot no
    # longer speaks. The mark outlives the snapshot it invalidates, so a
    # snapshot written before the mutation is ignored even if it lingers.
    def invalidate_power_window
      Rails.cache.write(power_states_invalidation_key, Time.now.utc.to_f,
                        expires_in: POWER_STATES_INVALIDATION_TTL)
    end

    # The background worker: the fleet read (or the cluster's per-node
    # fan-out), the snapshot write, and — SCVMM mode only — the id-hint
    # cache's fleet fill: every row names both identities.
    def power_states_refresh
      rows = power_states_rows
      snapshot = { started_at: Time.now.utc.to_f,
                   rows: rows.each_with_object({}) do |row, map|
                           vmid = row[:id].to_s.downcase
                           next if vmid.empty?

                           map[vmid] = row[:state]
                         end }
      Rails.cache.write(power_states_key, snapshot, expires_in: POWER_STATES_TTL)
      scvmm_remember_ids(rows) if scvmm_management?
      snapshot
    end

    private

    # The mode dispatch: SCVMM's rows carry the control plane's own state
    # words (mapped through the fabric's enum, and keeping the SCVMM id
    # beside the state — the refresh fills the id-hint cache from these very
    # rows); the direct rows arrive already mapped by fog's own enum.
    def power_states_rows
      return scvmm_power_rows if scvmm_management?
      return client.get_vm_states unless cluster_endpoint?

      cluster_power_state_rows
    end

    def scvmm_power_rows
      client.get_scvmm_vm_states.map do |row|
        { id: row[:id], state: Fog::Hyperv::Utils::Scvmm.vm_state(row[:state]), scvmm_id: row[:scvmm_id] }
      end
    end

    # The cluster fan-out: the endpoint's own read first, then one read per
    # node the endpoint does not serve — composed on THIS thread (the
    # per-node clients track here and close with this worker), read under a
    # bounded worker pool. A node that will not answer costs its own rows —
    # its machines answer the window's :missing and the real read decides.
    def cluster_power_state_rows
      sources = cluster_state_sources
      answers = Array.new(sources.size) { [] }
      queue = Queue.new
      sources.each_with_index { |source, index| queue << [index, source] }
      workers = [sources.size, ClusterNodeServers::MAX_CONCURRENT_NODE_READS].min.times.map do
        Thread.new do
          Rails.application.executor.wrap do
            until (item = ForemanHyperv::QueueDrain.pop(queue)).nil?
              index, source = item
              answers[index] = power_state_read(source, index)
            end
          end
        end
      end
      workers.each(&:join)
      answers.flatten
    end

    def power_state_read(source, index)
      source[:read].call
    rescue StandardError => e
      message = "Hyper-V node #{source[:node] || 'endpoint'} of cluster #{name} did not answer the " \
                "power-status read: #{e.class}: #{e.message.to_s.lines.first.to_s.strip}"
      Rails.logger.warn(message) if index.positive?
      raise if index.zero?

      []
    end

    def cluster_state_sources
      cluster = endpoint_cluster
      return [{ node: nil, read: -> { client.get_vm_states } }] if cluster.nil?

      names = begin
        Array(cached_cluster_nodes(cluster)).map { |node| node.name.to_s.strip }.reject(&:empty?)
      rescue StandardError => e
        # An unreadable node list costs the fan-out its reach: the endpoint's
        # own rows still answer, and the window's :missing lets the real read
        # decide about machines on the nodes it could not name.
        Rails.logger.warn "Hyper-V cluster node list for #{name} could not be read for the power-status " \
                          "fan-out: #{e.class}: #{e.message.to_s.lines.first.to_s.strip}"
        []
      end
      sources = [{ node: nil, read: -> { client.get_vm_states } }]
      names.each do |node|
        next if endpoint_serves_node?(node)

        begin
          node_client = client_for_node(node)
        rescue StandardError => e
          Rails.logger.warn "Hyper-V node #{node} of cluster #{name} could not be composed for the " \
                            "power-status read: #{e.class}: #{e.message.to_s.lines.first.to_s.strip}"
          next
        end
        sources << { node: node, read: -> { node_client.get_vm_states } }
      end
      sources
    end

    # Cold or invalidated: one coalesced refresh, polled briefly. A snapshot
    # that arrives answers immediately; when nothing arrives inside the
    # ceiling the window answers unavailable — never a live per-VM dial.
    def power_states_cold(key)
      power_states_refresh_async
      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + POWER_STATES_POLL_CEILING
      loop do
        snapshot = power_states_snapshot
        return snapshot[:rows].key?(key) ? [:known, snapshot[:rows][key]] : [:missing, nil] if snapshot

        break if Process.clock_gettime(Process::CLOCK_MONOTONIC) >= deadline

        sleep POWER_STATES_POLL_INTERVAL
      end
      [:unavailable, nil]
    end

    # The snapshot, or nil when absent, malformed, or overtaken by an
    # invalidation mark: a snapshot older than the mark is ignored.
    def power_states_snapshot
      snapshot = Rails.cache.read(power_states_key)
      return nil unless snapshot.is_a?(Hash) && snapshot[:rows].is_a?(Hash)
      return nil if snapshot[:started_at].to_f < Rails.cache.read(power_states_invalidation_key).to_f

      snapshot
    end

    def power_states_refresh_async
      ForemanHyperv::BackgroundRead.start(power_states_lock_key, id, lock_for: POWER_STATES_LOCK_TTL,
                                          &:power_states_refresh)
    end

    def power_states_key
      "foreman_hyperv/power-states/#{id}/#{connection_fingerprint}"
    end

    def power_states_invalidation_key
      "foreman_hyperv/power-states-inv/#{id}/#{connection_fingerprint}"
    end

    def power_states_lock_key
      "#{ForemanHyperv::BackgroundRead::LOCK_PREFIX}/power-states/#{id}"
    end
  end
end
