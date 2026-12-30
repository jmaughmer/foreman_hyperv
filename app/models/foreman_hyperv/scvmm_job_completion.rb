# frozen_string_literal: true

require 'securerandom'

module ForemanHyperv
  # Owns the SCVMM job finish, its cache markers, and host reconciliation.
  class ScvmmJobCompletion
    SCVMM_FINISH_READY_PREFIX = 'foreman_hyperv/scvmm-finish-ready/'
    SCVMM_FINISH_READY_TTL = 1.hour
    TERMINAL_MARKER_STATES = %w[ready failed finished].freeze
    SCVMM_MARKER_LOCK_TTL = 1
    SCVMM_MARKER_LOCK_WAIT = 2
    SCVMM_MARKER_LOCK_RETRY = 0.01
    SCVMM_MARKER_REVISION_TTL = 7 * 24 * 60 * 60

    SCVMM_HOST_COMMIT_ATTEMPTS = 5
    SCVMM_HOST_COMMIT_INTERVAL = 1

    HOST_MISSING_REFUSAL =
      N_('The SCVMM create job finished, but no Foreman host for the machine %{name} ' \
         '(SCVMM id %{scvmm_id}) could be found to reconcile its identity and network. ' \
         'The machine was not powered on; the job\'s outcome and the host record are ' \
         'the operator\'s to check.')

    SCVMM_FINISH_INCOMPLETE_REFUSAL =
      N_('The SCVMM post-create finish did not complete: %{details}. Whatever succeeded ' \
         'before the failed step is already on the machine; the host\'s edit or the VMM ' \
         'console finishes the rest.')

    SCVMM_TERMINAL_WRITE_REFUSAL =
      N_('The SCVMM job completed, but its %{state} marker could not be written; ' \
         'the job wait cannot report success.')

    def initialize(compute_resource)
      @resource = compute_resource
    end

    # Returns the job state, or a terminal/missing/read-error result for the wait.
    def poll_job(job_id)
      job = client.get_scvmm_job(id: job_id)
      return { status: nil } unless job.is_a?(Hash)

      { status: job[:status].to_s, job: job }
    rescue Fog::Errors::NotFound
      { gone: true }
    rescue StandardError => e
      yield e if block_given?
      { status: nil }
    end

    # rubocop:disable-next Metrics/ParameterLists -- the Dynflow input names each completion field
    def finish(scvmm_id, start_after:, interfaces:, host_expected:, vm_name:, job_id: nil, settings: {})
      marker = marker_snapshot(scvmm_id)
      matching_marker = marker_matches_job?(marker, job_id)
      return marker['vm_id'] if ready?(marker) && matching_marker
      return finish_interrupted(marker, scvmm_id, job_id: job_id) if finished?(marker) && matching_marker

      vm_id = finish_machine(scvmm_id, interfaces: interfaces, host_expected: host_expected, vm_name: vm_name,
                                       job_id: job_id, settings: settings)
      write_terminal!('finished', scvmm_id, vm_id: vm_id, job_id: job_id) if start_after
      start(vm_id, scvmm_id) if start_after
      write_terminal!('ready', scvmm_id, vm_id: vm_id, job_id: job_id)
      vm_id
    end

    def fail(scvmm_id, error:, job_id: nil)
      write_failed(scvmm_id, error: error, job_id: job_id)
    end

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

    def write_ready(scvmm_id, vm_id:, job_id: nil)
      write_marker(scvmm_id, { 'vm_id' => vm_id, 'state' => 'ready', 'job_id' => job_id }.compact,
                   expires_in: SCVMM_FINISH_READY_TTL)
    end

    def write_finished(scvmm_id, vm_id:, job_id: nil)
      write_marker(scvmm_id, { 'vm_id' => vm_id, 'state' => 'finished', 'job_id' => job_id }.compact,
                   expires_in: SCVMM_FINISH_READY_TTL)
    end

    def write_failed(scvmm_id, error:, job_id: nil)
      write_marker(scvmm_id, { 'state' => 'failed', 'job_id' => job_id, 'error' => error }.compact,
                   expires_in: SCVMM_FINISH_READY_TTL)
    end

    def host_for_wait(scvmm_id)
      candidates = host_uuid_candidates(nil, scvmm_id)
      return nil if candidates.empty?

      find_host_by_uuid(candidates)
    end

    def error_details(job)
      return '' unless job.is_a?(Hash)

      parts = [job[:error_code].presence && "code #{job[:error_code]}",
               job[:error_message].presence,
               job[:recommended_action].presence && "recommended: #{job[:recommended_action]}"]
      ForemanHyperv::Text.sanitize(parts.compact.join('; ').truncate(500))
    end

    def reconcile_host_uuid(row, host_expected:, vm_name:)
      vmid = row[:id].presence
      return nil unless vmid

      host = find_committed_host(vmid, row[:scvmm_id].to_s)
      if host.nil?
        if host_expected
          raise Foreman::Exception,
                format(_(HOST_MISSING_REFUSAL),
                       name: ForemanHyperv::Text.sanitize(vm_name),
                       scvmm_id: ForemanHyperv::Text.sanitize(row[:scvmm_id]))
        end

        resource.logger.warn "Hyperv #{resource.name}: no committed host matched " \
                             "#{ForemanHyperv::Text.sanitize(vmid)} after SCVMM job wait; " \
                             'UUID/NIC reconciliation skipped'
        return nil
      end
      resource.bootdisk_ride.write_alias(vmid, row[:scvmm_id]) if row[:scvmm_id].present?
      return host if host.uuid.to_s.casecmp(vmid.to_s).zero?

      host.update_column(:uuid, vmid) # rubocop:disable Rails/SkipsModelValidations -- identity correction
      resource.logger.info "Hyperv #{resource.name}: reconciled a machine's uuid to its " \
                           'materialized VMId after the job wait'
      host
    end

    def find_committed_host(vmid, scvmm_id)
      candidates = host_uuid_candidates(vmid, scvmm_id)
      return nil if candidates.empty?

      attempts = SCVMM_HOST_COMMIT_ATTEMPTS
      interval = SCVMM_HOST_COMMIT_INTERVAL
      attempts.times do |attempt|
        host = find_host_by_uuid(candidates)
        return host if host
        break if attempt + 1 >= attempts

        sleep interval
      end
      nil
    end

    def refuse_incomplete_finish!(result)
      return if result[:completed]

      details = finish_failure_details(result)
      resource.logger.warn "Hyperv #{resource.name}: the SCVMM post-create finish did not complete: #{details}"
      refusal = SCVMM_FINISH_INCOMPLETE_REFUSAL
      raise Foreman::Exception, format(_(refusal), details: details)
    end

    def finish_failure_details(result)
      step = Array(result[:steps]).find { |entry| entry[:result].to_s == 'failed' }
      return 'the finisher reported an incomplete run with no failed step named' unless step

      label = step[:target].presence ? "#{step[:name]} (#{step[:target]})" : step[:name]
      ForemanHyperv::Text.sanitize("#{label}: #{step[:message]}".truncate(500))
    end

    def finish_payload(row, scvmm_id, interfaces, settings)
      adapter_rows = finish_adapter_rows(interfaces)
      payload = {
        id: row[:id].presence || scvmm_id,
        scvmm_id: row[:scvmm_id].presence || scvmm_id,
        network_adapters: adapter_rows,
        existing_adapter_ids: Array(settings[:existing_adapter_ids])
      }.merge(settings.except(:avoid_macs, :existing_adapter_ids).compact)
      payload[:avoid_macs] = finish_avoid_macs(adapter_rows, settings)
      payload
    end

    private

    attr_reader :resource

    def finish_avoid_macs(adapter_rows, settings)
      pool_rows = adapter_rows.map { |row| { mac_address_pool: row[:mac_address_pool] } }
      default_pool = settings[:default_mac_pool]
      pool_rows << { mac_address_pool: default_pool } if default_pool
      (Array(settings[:avoid_macs]) + resource.scvmm_nics.macs_to_avoid(pool_rows)).uniq
    end

    def client
      resource.client
    end

    # Everything before the start. A boot disk transfer waits for the result, so it learns of
    # every error here. An error of the start is not one: its marker lets a retry only start.
    # rubocop:disable-next Metrics/ParameterLists -- the job identity belongs to this completion
    def finish_machine(scvmm_id, interfaces:, host_expected:, vm_name:, job_id:, settings:)
      row = client.get_scvmm_vm(id: scvmm_id)
      host = reconcile_host_uuid(row, host_expected: host_expected, vm_name: vm_name)
      result = client.finish_scvmm_vm(**finish_payload(row, scvmm_id, interfaces, settings))
      resource.scvmm_remember_ids([result[:vm]])
      refuse_incomplete_finish!(result)
      resource.scvmm_nics.reconcile(host, result)
      result.dig(:vm, :id).presence || row[:id].presence || scvmm_id
    rescue StandardError => e
      write_failed(scvmm_id, error: ForemanHyperv::Text.sanitize(e.message.to_s.truncate(500)), job_id: job_id)
      raise
    end

    def finish_interrupted(marker, scvmm_id, job_id:)
      vm_id = marker['vm_id']
      start(vm_id, scvmm_id)
      write_terminal!('ready', scvmm_id, vm_id: vm_id, job_id: job_id)
      vm_id
    end

    def write_terminal!(state, scvmm_id, vm_id:, job_id:)
      written = if state == 'finished'
                  write_finished(scvmm_id, vm_id: vm_id, job_id: job_id)
                else
                  write_ready(scvmm_id, vm_id: vm_id, job_id: job_id)
                end
      return if written

      raise Foreman::Exception, format(_(SCVMM_TERMINAL_WRITE_REFUSAL), state: state)
    end

    def start(vm_id, scvmm_id)
      client.start_scvmm_vm(id: vm_id, scvmm_id: scvmm_id)
      resource.invalidate_power_window
    end

    # Rails.cache has no portable compare-and-swap. The short-lived
    # unless_exist lock is shared by every Puma worker using this cache.
    # A late writer may not replace the marker owned by another job. An
    # untagged legacy marker is replaced by the first identified writer.
    def write_marker(scvmm_id, marker, expires_in:, replace: false)
      key = ready_key(scvmm_id)
      # Allocate before waiting for the lock: a delayed writer keeps its
      # invocation order even when a newer terminal marker wins the lock.
      revision = next_marker_revision(key)
      lock_key = "#{key}/lock"
      token = SecureRandom.hex(16)
      return false unless acquire_marker_lock(lock_key, token)

      begin
        current = marker_snapshot(scvmm_id)
        return false if stale_marker_revision?(key, revision)

        current_job = current['job_id']
        new_job = marker['job_id']
        if replace == :pending && TERMINAL_MARKER_STATES.include?(current['state'])
          # An identified pending write may replace a legacy terminal marker
          # that has no job identity. A tagged terminal marker needs revision
          # ordering, except that the same job can never resurrect it.
          return false if new_job.blank?
          return false if current_job.present? && current_job.to_s == new_job.to_s
          return false if revision.nil? && current_job.present?
        end
        return false if !replace && current.present? && current_job.present? &&
                        (new_job.blank? || current_job.to_s != new_job.to_s)

        # The lease can expire while this writer is between its checks and
        # the write. The write helper checks both fences again.
        fence = { lock_key: lock_key, token: token, revision: revision }
        write_marker_value(key, current, marker, expires_in, fence)
      ensure
        release_marker_lock(lock_key, token)
      end
    end

    # Where the store offers compare-and-delete, pair it with an
    # unless_exist write. The second writer therefore loses the write even
    # when the lease expires between the fence check and the cache write.
    def write_marker_value(key, current, marker, expires_in, fence)
      cache = Rails.cache
      return false unless marker_lock_owned?(fence[:lock_key], fence[:token])
      return false if stale_marker_revision?(key, fence[:revision])

      if cache.respond_to?(:compare_and_delete)
        return false unless current.empty? || cache.compare_and_delete(key, current)
      else
        # Without compare-and-delete, remove the old value before the
        # unless_exist write. A replacement writer that won the expired lease
        # therefore remains in place instead of being overwritten by this one.
        cache.delete(key) unless current.empty?
      end

      cache.write(key, marker, expires_in: expires_in, unless_exist: true)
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
      cache = Rails.cache
      # Rails.cache has no portable compare-and-delete. Stores without it
      # retain the lease until expiry, so an old owner can never delete a
      # replacement owner's lock. A cache with atomic compare-and-delete can
      # release immediately without introducing a read/delete race.
      cache.compare_and_delete(key, token) if cache.respond_to?(:compare_and_delete)
    rescue NotImplementedError, StandardError
      nil
    end

    def marker_matches_job?(marker, job_id)
      job_id.blank? || marker['job_id'].to_s == job_id.to_s
    end

    def ready?(marker)
      marker.is_a?(Hash) && marker['state'] == 'ready'
    end

    def finished?(marker)
      marker.is_a?(Hash) && marker['state'] == 'finished'
    end

    def find_host_by_uuid(candidates)
      Host::Managed.where('compute_resource_id = ? AND LOWER(uuid) IN (?)', resource.id, candidates).first
    end

    def host_uuid_candidates(*identities)
      identities.filter_map { |value| value.to_s.strip.downcase.presence }
    end

    def finish_adapter_rows(interfaces)
      rows = Array(interfaces).map(&:deep_symbolize_keys)
      resource.scvmm_nics.create_children(rows).each_with_index.map do |(child, position), index|
        compute = ScvmmNics.settings(rows[position])
        {
          index: index,
          mac_address: child[:mac_address] || rows[position][:chosen_mac],
          mac_address_pool: child[:mac_address_pool],
          vlan_id: child[:vlan_id],
          ipv4_address_pool: compute[:ipv4_address_pool_id].presence,
          ip_address: compute[:ip].presence,
          ipv6_address_pool: compute[:ipv6_address_pool_id].presence,
          ip6_address: compute[:ip6].presence
        }.compact
      end
    end
  end
end
