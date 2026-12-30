# frozen_string_literal: true

module ForemanHyperv
  # Owns the SCVMM job finish and host reconciliation.
  class ScvmmJobCompletion
    include ForemanHyperv::ScvmmMarkerCoordination

    # Keep the original public constants available to callers.
    SCVMM_FINISH_READY_PREFIX = ScvmmMarkerCoordination::SCVMM_FINISH_READY_PREFIX
    SCVMM_FINISH_READY_TTL = ScvmmMarkerCoordination::SCVMM_FINISH_READY_TTL
    TERMINAL_MARKER_STATES = ScvmmMarkerCoordination::TERMINAL_MARKER_STATES
    SCVMM_MARKER_LOCK_TTL = ScvmmMarkerCoordination::SCVMM_MARKER_LOCK_TTL
    SCVMM_MARKER_LOCK_WAIT = ScvmmMarkerCoordination::SCVMM_MARKER_LOCK_WAIT
    SCVMM_MARKER_LOCK_RETRY = ScvmmMarkerCoordination::SCVMM_MARKER_LOCK_RETRY
    SCVMM_MARKER_REVISION_TTL = ScvmmMarkerCoordination::SCVMM_MARKER_REVISION_TTL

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
      if marker['job_id'].present? && (job_id.blank? || !matching_marker)
        raise Foreman::Exception, format(_(SCVMM_TERMINAL_WRITE_REFUSAL), state: 'stale')
      end
      return ready_result(marker['vm_id'], scvmm_id, job_id: job_id) if ready?(marker) && matching_marker
      return finish_interrupted(marker, scvmm_id, job_id: job_id) if finished?(marker) && matching_marker

      vm_id = with_job_fence(scvmm_id, marker, job_id: job_id) do
        finish_machine(scvmm_id, interfaces: interfaces, host_expected: host_expected, vm_name: vm_name,
                                 job_id: job_id, settings: settings)
      end
      if start_after
        write_terminal!('finished', scvmm_id, vm_id: vm_id, job_id: job_id,
                                              generation: marker['generation'])
      end
      start_fenced(vm_id, scvmm_id, job_id: job_id) if start_after
      write_terminal!('ready', scvmm_id, vm_id: vm_id, job_id: job_id,
                                         generation: marker['generation'])
      ready_result(vm_id, scvmm_id, job_id: job_id)
    end

    def fail(scvmm_id, error:, job_id: nil)
      write_failed!(scvmm_id, error: error, job_id: job_id)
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

    # Keep the lifecycle operation in the job generation that authenticated it.
    def with_job_fence(scvmm_id, marker, job_id:)
      refuse_stale_marker(scvmm_id, marker, job_id: job_id)
      result = yield
      refuse_stale_marker(scvmm_id, marker, job_id: job_id)
      result
    end

    def refuse_stale_marker(scvmm_id, marker, job_id:)
      current = marker_snapshot(scvmm_id)
      same_marker = current == marker
      same_job = current['job_id'].blank? || marker_matches_job?(current, job_id)
      return if same_marker && same_job

      raise Foreman::Exception, format(_(SCVMM_TERMINAL_WRITE_REFUSAL), state: 'stale')
    end

    # Power-on belongs to the job which wrote the finished marker. In
    # particular, a retry must not start a replacement job's machine.
    def start_fenced(vm_id, scvmm_id, job_id:)
      marker = marker_snapshot(scvmm_id)
      same_job = marker['job_id'].blank? || marker_matches_job?(marker, job_id)
      unless finished?(marker) && same_job
        raise Foreman::Exception, format(_(SCVMM_TERMINAL_WRITE_REFUSAL), state: 'stale')
      end

      with_job_fence(scvmm_id, marker, job_id: job_id) do
        start(vm_id, scvmm_id)
      end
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
      write_failed!(scvmm_id,
                    error: ForemanHyperv::Text.sanitize(e.message.to_s.truncate(500)), job_id: job_id)
      raise
    end

    def finish_interrupted(marker, scvmm_id, job_id:)
      vm_id = marker['vm_id']
      start_fenced(vm_id, scvmm_id, job_id: job_id)
      write_terminal!('ready', scvmm_id, vm_id: vm_id, job_id: job_id,
                                         generation: marker['generation'])
      ready_result(vm_id, scvmm_id, job_id: job_id)
    end

    def write_failed!(scvmm_id, error:, job_id:)
      written = write_failed(scvmm_id, error: error, job_id: job_id)
      return true if written

      raise Foreman::Exception, format(_(SCVMM_TERMINAL_WRITE_REFUSAL), state: 'failed')
    end

    # A replacement may win after the ready write. Never return the old
    # machine as a successful result unless the published marker still owns it.
    def ready_result(vm_id, scvmm_id, job_id:)
      marker = marker_snapshot(scvmm_id)
      return vm_id if ready?(marker) && marker['vm_id'].to_s == vm_id.to_s &&
                      marker_matches_job?(marker, job_id)

      raise Foreman::Exception, format(_(SCVMM_TERMINAL_WRITE_REFUSAL), state: 'stale')
    end

    def write_terminal!(state, scvmm_id, vm_id:, job_id:, generation: nil)
      written = if state == 'finished'
                  write_finished(scvmm_id, vm_id: vm_id, job_id: job_id, generation: generation)
                else
                  write_ready(scvmm_id, vm_id: vm_id, job_id: job_id, generation: generation)
                end
      return if written

      raise Foreman::Exception, format(_(SCVMM_TERMINAL_WRITE_REFUSAL), state: state)
    end

    def start(vm_id, scvmm_id)
      client.start_scvmm_vm(id: vm_id, scvmm_id: scvmm_id)
      resource.invalidate_power_window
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
