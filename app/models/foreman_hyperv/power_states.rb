# frozen_string_literal: true

module ForemanHyperv
  # Shared, briefly cached power states for the Hosts page; lookups never dial per machine.
  module PowerStates
    # Cache and single-flight timing shared by every Hosts-page lookup.
    POWER_STATES_TTL = 60.seconds
    POWER_STATES_FRESH_WINDOW = 15.seconds
    POWER_STATES_POLL_INTERVAL = 0.2
    POWER_STATES_POLL_CEILING = 2.5
    POWER_STATES_INVALIDATION_TTL = 120.seconds
    POWER_STATES_LOCK_TTL = 60.seconds

    # Incomplete reads answer unavailable: per-machine lookups would dial once per row.
    def power_state_lookup(uuid)
      key = uuid.to_s.downcase
      snapshot = power_states_snapshot
      return power_states_cold(key) if snapshot.nil?

      age = Time.now.utc.to_f - snapshot[:started_at].to_f
      power_states_refresh_async if age >= POWER_STATES_FRESH_WINDOW
      power_states_answer(snapshot, key)
    end

    # The longer-lived mark invalidates snapshots written before the mutation.
    def invalidate_power_window
      Rails.cache.write(power_states_invalidation_key, Time.now.utc.to_f,
                        expires_in: POWER_STATES_INVALIDATION_TTL)
    end

    # Timestamp before reading so a concurrent power action invalidates the snapshot.
    def power_states_refresh
      started_at = Time.now.utc.to_f
      rows, complete = power_states_read
      snapshot = { started_at: started_at, incomplete: !complete,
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

    def power_states_answer(snapshot, key)
      return [:known, snapshot[:rows][key]] if snapshot[:rows].key?(key)

      [snapshot[:incomplete] ? :unavailable : :missing, nil]
    end

    # SCVMM rows retain their ids for the refresh's id-hint cache; direct rows are already mapped.
    def power_states_read
      return [scvmm_power_rows, true] if scvmm_management?
      return cluster_power_states if cluster_endpoint?

      [client.get_vm_states, !@cluster_probe_raised]
    end

    def scvmm_power_rows
      client.get_scvmm_vm_states.map do |row|
        { id: row[:id], state: Fog::Hyperv::Utils::Scvmm.vm_state(row[:state]), scvmm_id: row[:scvmm_id] }
      end
    end

    # A node that does not answer costs only its own machines; the endpoint's failure raises.
    def cluster_power_states
      nodes = power_state_nodes
      answers = NodeFanOut.new(self).read(nodes || [], endpoint: -> { client.get_vm_states }, &:get_vm_states)
      failed, answered = answers.partition(&:error)
      failed.each do |answer|
        Rails.logger.warn "Hyper-V node #{answer.node} of cluster #{name} did not answer the power-status read: " \
                          "#{answer.error.class}: #{answer.error.message.to_s.lines.first.to_s.strip}"
      end
      [answered.flat_map(&:value), !nodes.nil? && failed.empty?]
    end

    # Nil without the node list: the endpoint still answers for its own machines.
    def power_state_nodes
      cluster = endpoint_cluster
      return nil if cluster.nil?

      Array(cached_cluster_nodes(cluster)).map { |node| node.name.to_s.strip }.reject(&:empty?)
    rescue StandardError => e
      Rails.logger.warn "Hyper-V cluster node list for #{name} could not be read for the power-status " \
                        "fan-out: #{e.class}: #{e.message.to_s.lines.first.to_s.strip}"
      nil
    end

    # Coalesce the cold refresh and poll briefly instead of dialing per VM.
    def power_states_cold(key)
      power_states_refresh_async
      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + POWER_STATES_POLL_CEILING
      loop do
        snapshot = power_states_snapshot
        return power_states_answer(snapshot, key) if snapshot

        break if Process.clock_gettime(Process::CLOCK_MONOTONIC) >= deadline

        sleep POWER_STATES_POLL_INTERVAL
      end
      [:unavailable, nil]
    end

    # Ignore absent, malformed, or pre-invalidation snapshots.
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
      connection_cache_key('power-states')
    end

    def power_states_invalidation_key
      connection_cache_key('power-states-inv')
    end

    def power_states_lock_key
      "#{ForemanHyperv::BackgroundRead::LOCK_PREFIX}/power-states/#{id}"
    end
  end
end
