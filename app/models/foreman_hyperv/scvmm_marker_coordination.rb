# frozen_string_literal: true

require 'securerandom'

module ForemanHyperv
  # Coordinates the cache markers shared by the SCVMM job wait and boot-disk
  # transfer. The completion object owns the machine lifecycle; this concern
  # owns marker snapshots, fencing, leases, and revision ordering.
  module ScvmmMarkerCoordination
    SCVMM_FINISH_READY_PREFIX = 'foreman_hyperv/scvmm-finish-ready/'
    SCVMM_FINISH_READY_TTL = 1.hour
    TERMINAL_MARKER_STATES = %w[ready failed finished].freeze
    SCVMM_MARKER_LOCK_TTL = 1
    SCVMM_MARKER_LOCK_WAIT = 2
    SCVMM_MARKER_LOCK_RETRY = 0.01
    SCVMM_MARKER_REVISION_TTL = 7 * 24 * 60 * 60

    def ready_key(scvmm_id)
      "#{SCVMM_FINISH_READY_PREFIX}#{resource.id}/#{scvmm_id.to_s.downcase}"
    end

    def read_ready(scvmm_id)
      Rails.cache.read(ready_key(scvmm_id))
    end

    # One cache read supplies every job field to a boot-disk waiter.
    def marker_snapshot(scvmm_id)
      marker = read_ready(scvmm_id)
      marker.is_a?(Hash) ? marker : {}
    end

    # The deadline of the job wait, while the machine is not finished.
    def deadline_at(scvmm_id)
      marker = read_ready(scvmm_id)
      marker['deadline_at'] if marker.is_a?(Hash)
    end

    # A new job replaces the previous marker so a transfer cannot keep waiting on it.
    # Outlives the deadline, so a transfer that starts late still finds it.
    def write_pending(scvmm_id, job_id:, deadline_at:)
      write_marker(scvmm_id,
                   { 'state' => 'pending', 'job_id' => job_id, 'deadline_at' => deadline_at },
                   expires_in: deadline_at - Time.now.to_i + SCVMM_FINISH_READY_TTL,
                   replace: :pending)
    end

    def write_ready(scvmm_id, vm_id:, job_id: nil, generation: nil)
      write_marker(scvmm_id, { 'vm_id' => vm_id, 'state' => 'ready', 'job_id' => job_id }.compact,
                   expires_in: SCVMM_FINISH_READY_TTL, generation: generation)
    end

    def write_finished(scvmm_id, vm_id:, job_id: nil, generation: nil)
      write_marker(scvmm_id, { 'vm_id' => vm_id, 'state' => 'finished', 'job_id' => job_id }.compact,
                   expires_in: SCVMM_FINISH_READY_TTL, generation: generation)
    end

    def write_failed(scvmm_id, error:, job_id: nil)
      write_marker(scvmm_id, { 'state' => 'failed', 'job_id' => job_id, 'error' => error }.compact,
                   expires_in: SCVMM_FINISH_READY_TTL)
    end

    private

    # Rails.cache has no portable compare-and-swap. The short-lived
    # unless_exist lock is shared by every Puma worker using this cache.
    # A late writer may not replace the marker owned by another job. An
    # untagged legacy marker is replaced by the first identified writer.
    def write_marker(scvmm_id, marker, expires_in:, replace: false, generation: nil)
      key = ready_key(scvmm_id)
      # Allocate before waiting for the lock: a delayed writer keeps its
      # invocation order even when a newer terminal marker wins the lock.
      revision = next_marker_revision(key)
      lock_key = "#{key}/lock"
      token = SecureRandom.hex(16)
      generation = revision if replace == :pending
      marker = marker.merge('write_token' => token)
      marker['generation'] = generation unless generation.nil?
      return false unless acquire_marker_lock(lock_key, token)

      begin
        current = marker_snapshot(scvmm_id)
        return false if stale_marker_revision?(key, revision)
        return false unless marker_transition_allowed?(current, marker, replace: replace,
                                                                        revision: revision,
                                                                        generation: generation)

        # The lease can expire while this writer is between its checks and
        # the write. The write helper checks both fences again.
        fence = { lock_key: lock_key, token: token, revision: revision, expires_in: expires_in,
                  current: current }
        written = write_marker_value(key, current, marker, expires_in, fence)
        if !written && current.empty? &&
           marker_lock_owned?(lock_key, token) && !stale_marker_revision?(key, revision)
          observed = marker_snapshot(scvmm_id)
          if observed.present? &&
             marker_transition_allowed?(observed, marker, replace: replace,
                                                          revision: revision,
                                                          generation: generation)
            fence = fence.merge(current: observed)
            written = write_marker_value(key, observed, marker, expires_in, fence)
          end
        end
        written && !fenced_marker_write?(key, marker, fence)
      ensure
        release_marker_lock(lock_key, token)
      end
    end

    def marker_transition_allowed?(current, marker, replace:, revision:, generation:)
      current_job = current['job_id']
      new_job = marker['job_id']
      # Without a revision, no writer can prove that a pending write is
      # newer than an existing identified or pending marker.
      return false if replace == :pending && revision.nil? &&
                      (current_job.present? || current['state'] == 'pending')

      if replace == :pending && TERMINAL_MARKER_STATES.include?(current['state'])
        # An identified pending write may replace a legacy terminal marker
        # that has no job identity. A tagged terminal marker needs revision
        # ordering, except that the same job can never resurrect it.
        return false if new_job.blank?
        return false if current_job.present? && current_job.to_s == new_job.to_s
      end
      # Revisions order writes, not the jobs which produced them.
      return false if !replace && current.present? && current_job.present? &&
                      (new_job.blank? ||
                       (current_job.to_s != new_job.to_s &&
                        (current['state'] != 'pending' || revision.nil? ||
                         marker['state'] == 'failed' ||
                         stale_terminal_generation?(generation, current))))

      true
    end

    # Native compare-and-delete and an unless_exist write make replacement
    # atomic where the store provides them. Other standard stores use the
    # lock-based equivalent below instead of failing every replacement.
    def write_marker_value(key, current, marker, expires_in, fence)
      cache = Rails.cache
      return false unless marker_lock_owned?(fence[:lock_key], fence[:token])
      return false if stale_marker_revision?(key, fence[:revision])

      if cache.respond_to?(:compare_and_delete)
        return false unless current.empty? || cache.compare_and_delete(key, current)

        written = false
        begin
          written = cache.write(key, marker, expires_in: expires_in, unless_exist: true)
        rescue NotImplementedError, StandardError
          written = false
        ensure
          restore_marker(key, current, expires_in) if !current.empty? && !written
        end
        return written
      end

      # An absent key needs no delete; unless_exist alone is the atomic claim.
      return cache.write(key, marker, expires_in: expires_in, unless_exist: true) if current.empty?

      replace_marker_without_compare_and_delete(key, current, marker, expires_in, fence)
    end

    # MemoryStore, RedisCacheStore and MemCacheStore all provide atomic
    # unless_exist writes, but not compare_and_delete. Hold a bounded lease
    # across the compare/delete/write sequence so a lease expiring in the
    # middle cannot admit a second writer. A crashed writer therefore cannot
    # leave the key locked forever; the next writer waits for the lease and
    # acquires it. If the store cannot provide these primitives, replacement
    # fails closed rather than performing a racy delete/write.
    def replace_marker_without_compare_and_delete(key, current, marker, expires_in, fence)
      cache = Rails.cache
      return false unless cache.respond_to?(:delete)

      lock_key = "#{key}/write"
      token = SecureRandom.hex(16)
      return false unless acquire_marker_lock(lock_key, token)

      delete_attempted = false
      delete_completed = false
      deleted = false
      lease_owned = false
      written = false
      begin
        return false unless cache.read(lock_key).to_s == token
        return false unless marker_lock_owned?(fence[:lock_key], fence[:token])
        return false if stale_marker_revision?(key, fence[:revision])
        return false unless (cache.read(key) || {}) == current

        # Recheck both leases and the value before the non-atomic delete.
        return false unless cache.read(lock_key).to_s == token
        return false unless marker_lock_owned?(fence[:lock_key], fence[:token])
        return false unless (cache.read(key) || {}) == current

        delete_attempted = true
        deleted = cache.delete(key)
        delete_completed = true
        return false unless deleted

        lease_owned = marker_lock_owned?(fence[:lock_key], fence[:token])
        return false unless lease_owned

        written = cache.write(key, marker, expires_in: expires_in, unless_exist: true)
      rescue NotImplementedError, StandardError
        # An exception from delete can happen after the value was removed.
        deleted = true if delete_attempted && !delete_completed
        lease_owned = true if delete_attempted && !delete_completed
        written = false
      ensure
        # A false delete commonly means the marker expired. Only a successful
        # delete (or an interrupted delete) may restore the prior value.
        restore_marker(key, current, expires_in) if deleted && lease_owned && !written
        release_write_lock(cache, lock_key, token)
      end
      written
    end

    def restore_marker(key, marker, expires_in)
      cache = Rails.cache
      return if cache.read(key)

      cache.write(key, marker, expires_in: expires_in, unless_exist: true)
    rescue NotImplementedError, StandardError
      false
    end

    def release_write_lock(cache, key, token)
      if cache.respond_to?(:compare_and_delete)
        cache.compare_and_delete(key, token)
      elsif cache.respond_to?(:synchronize)
        # MemoryStore exposes a reentrant monitor, making ownership check and
        # release atomic without leaving each lease to expire.
        cache.synchronize do
          cache.delete(key) if cache.read(key).to_s == token
        end
      end
      # Other stores without compare-and-delete leave the lease to expire so
      # a read/delete release cannot remove a replacement owner's lease.
    rescue NotImplementedError, StandardError
      nil
    end

    def next_marker_revision(key)
      revision_key = "#{key}/revision"
      Rails.cache.write(
        revision_key,
        0,
        unless_exist: true,
        raw: true,
        expires_in: SCVMM_MARKER_REVISION_TTL
      )
      revision = Rails.cache.increment(revision_key, 1)
      revision if revision
    rescue NotImplementedError, StandardError
      nil
    end

    def stale_marker_revision?(key, revision)
      return false unless revision

      current = Rails.cache.read("#{key}/revision")
      current.present? && revision.to_i < current.to_i
    rescue NotImplementedError, StandardError
      true
    end

    def acquire_marker_lock(key, token)
      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + SCVMM_MARKER_LOCK_WAIT
      loop do
        if Rails.cache.write(key, token, unless_exist: true, expires_in: SCVMM_MARKER_LOCK_TTL) &&
           marker_lock_owned?(key, token)
          return true
        end
        return false if Process.clock_gettime(Process::CLOCK_MONOTONIC) >= deadline

        sleep SCVMM_MARKER_LOCK_RETRY
      end
    rescue NotImplementedError, StandardError
      false
    end

    def marker_lock_owned?(key, token)
      Rails.cache.read(key).to_s == token
    rescue NotImplementedError, StandardError
      false
    end

    def release_marker_lock(key, token)
      release_write_lock(Rails.cache, key, token)
    end

    # A writer whose lease was replaced must not leave its marker behind.
    # An expired lease with no replacement is still a successful write.
    def fenced_marker_write?(key, marker, fence)
      replaced = replacement_lock?(fence)
      return false unless replaced || stale_marker_revision?(key, fence[:revision])

      rollback_marker_write(key, marker, fence)
      true
    end

    # Restore the prior value without overwriting a concurrent replacement.
    # Non-CAS stores serialize the read/delete with the write lease and fail
    # closed if that lease is lost while the delete is in flight.
    def rollback_marker_write(key, marker, fence = nil)
      cache = Rails.cache
      return delete_marker_write(key, marker) unless fence

      previous = fence[:current]
      expires_in = fence[:expires_in] || SCVMM_FINISH_READY_TTL
      if cache.respond_to?(:compare_and_delete)
        return unless fence.key?(:current) || marker_lock_owned?(fence[:lock_key], fence[:token])
        return unless cache.compare_and_delete(key, marker)

        restore_marker(key, previous, expires_in) if previous.present?
        return
      end
      return unless cache.respond_to?(:delete)
      # Legacy callers without a snapshot retain the fail-closed behavior.
      return unless fence.key?(:current) || marker_lock_owned?(fence[:lock_key], fence[:token])

      lock_key = "#{key}/write"
      token = SecureRandom.hex(16)
      return unless acquire_marker_lock(lock_key, token)

      begin
        return unless cache.read(lock_key).to_s == token
        return unless (cache.read(key) || {}) == marker
        return unless cache.delete(key)
        return unless cache.read(lock_key).to_s == token

        restore_marker(key, previous, expires_in) if previous.present?
      ensure
        release_write_lock(cache, lock_key, token)
      end
    rescue NotImplementedError, StandardError
      nil
    end

    def replacement_lock?(fence)
      owner = Rails.cache.read(fence[:lock_key])
      owner.present? && owner.to_s != fence[:token].to_s
    rescue NotImplementedError, StandardError
      true
    end

    def delete_marker_write(key, marker)
      cache = Rails.cache
      cache.compare_and_delete(key, marker) if cache.respond_to?(:compare_and_delete)
    rescue NotImplementedError, StandardError
      nil
    end

    def marker_matches_job?(marker, job_id)
      return false if job_id.blank? && marker['job_id'].present?

      job_id.blank? || marker['job_id'].to_s == job_id.to_s
    end

    def stale_terminal_generation?(generation, current)
      return false if generation.nil? || current['generation'].nil?
      return false unless current['state'] == 'pending'

      generation.to_i <= current['generation'].to_i
    end

    def ready?(marker)
      marker.is_a?(Hash) && marker['state'] == 'ready'
    end

    def finished?(marker)
      marker.is_a?(Hash) && marker['state'] == 'finished'
    end
  end
end
