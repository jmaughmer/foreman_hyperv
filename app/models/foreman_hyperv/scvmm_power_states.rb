# frozen_string_literal: true

module ForemanHyperv
  # The Hosts-page power-status window (SCVMM): ONE fleet read
  # (get_scvmm_vm_states) populates a short snapshot every status lookup
  # answers from, single-flight coalesced per resource. The lookup is
  # TRI-STATE — the window either knows the machine, knows it is absent, or
  # could not read; the stand-in answers accordingly and NEVER falls through
  # to a live per-VM read storm (50 hosts must cost one read, not 50).
  # Power mutations invalidate immediately: Foreman calls vm.start / vm.stop
  # on the fog model directly, bypassing the resource's save surface.
  module ScvmmPowerStates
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
    def scvmm_power_state_lookup(uuid)
      key = uuid.to_s.downcase
      snapshot = scvmm_power_states_snapshot
      return scvmm_power_states_cold(key) if snapshot.nil?

      age = Time.now.utc.to_f - snapshot[:started_at].to_f
      scvmm_power_states_refresh_async if age >= POWER_STATES_FRESH_WINDOW
      snapshot[:rows].key?(key) ? [:known, snapshot[:rows][key]] : [:missing, nil]
    end

    # A power mutation (or a create/destroy) just landed: the snapshot no
    # longer speaks. The mark outlives the snapshot it invalidates, so a
    # snapshot written before the mutation is ignored even if it lingers.
    def invalidate_scvmm_power_window
      return unless scvmm_management?

      Rails.cache.write(power_states_invalidation_key, Time.now.utc.to_f,
                        expires_in: POWER_STATES_INVALIDATION_TTL)
    end

    # The background worker: the one fleet read, the snapshot write, and the
    # scvmm_id hint cache's fleet fill — every row names both identities.
    def scvmm_power_states_refresh
      rows = client.get_scvmm_vm_states
      snapshot = { started_at: Time.now.utc.to_f,
                   rows: rows.each_with_object({}) do |row, map|
                           vmid = row[:id].to_s.downcase
                           next if vmid.empty?

                           map[vmid] = Fog::Hyperv::Utils::Scvmm.vm_state(row[:state])
                         end }
      Rails.cache.write(power_states_key, snapshot, expires_in: POWER_STATES_TTL)
      scvmm_remember_ids(rows)
      snapshot
    end

    private

    # Cold or invalidated: one coalesced refresh, polled briefly. A snapshot
    # that arrives answers immediately; when nothing arrives inside the
    # ceiling the window answers unavailable — never a live per-VM dial.
    def scvmm_power_states_cold(key)
      scvmm_power_states_refresh_async
      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + POWER_STATES_POLL_CEILING
      loop do
        snapshot = scvmm_power_states_snapshot
        return snapshot[:rows].key?(key) ? [:known, snapshot[:rows][key]] : [:missing, nil] if snapshot

        break if Process.clock_gettime(Process::CLOCK_MONOTONIC) >= deadline

        sleep POWER_STATES_POLL_INTERVAL
      end
      [:unavailable, nil]
    end

    # The snapshot, or nil when absent, malformed, or overtaken by an
    # invalidation mark: a snapshot older than the mark is ignored.
    def scvmm_power_states_snapshot
      snapshot = Rails.cache.read(power_states_key)
      return nil unless snapshot.is_a?(Hash) && snapshot[:rows].is_a?(Hash)
      return nil if snapshot[:started_at].to_f < Rails.cache.read(power_states_invalidation_key).to_f

      snapshot
    end

    def scvmm_power_states_refresh_async
      ForemanHyperv::BackgroundRead.start(power_states_lock_key, id, lock_for: POWER_STATES_LOCK_TTL,
                                          &:scvmm_power_states_refresh)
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
