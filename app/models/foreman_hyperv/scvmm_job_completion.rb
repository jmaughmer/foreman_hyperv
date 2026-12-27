# frozen_string_literal: true

module ForemanHyperv
  # Owns the SCVMM job finish, its cache markers, and host reconciliation.
  class ScvmmJobCompletion
    # The compute-resource surface used by the finisher.
    class ResourceAdapter
      def initialize(compute_resource)
        @compute_resource = compute_resource
      end

      delegate :client, :id, :name, :logger, to: :compute_resource

      def write_bootdisk_alias(vm_id, scvmm_id)
        compute_resource.send(:write_bootdisk_alias, vm_id, scvmm_id)
      end

      def remember_ids(rows)
        compute_resource.send(:scvmm_remember_ids, rows)
      end

      def scvmm_compose_nic_children(rows)
        compute_resource.send(:scvmm_compose_nic_children, rows)
      end

      def scvmm_nic_compute(row)
        compute_resource.send(:scvmm_nic_compute, row)
      end

      def reconcile_host_nics(host, result)
        compute_resource.send(:scvmm_reconcile_host_nics, host, result)
      end

      private

      attr_reader :compute_resource
    end
    private_constant :ResourceAdapter

    def initialize(compute_resource)
      @resource = ResourceAdapter.new(compute_resource)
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
    def finish(scvmm_id, start_after:, interfaces:, host_expected:, vm_name:, settings: {})
      marker = read_ready(scvmm_id)
      return marker['vm_id'] if ready?(marker)
      return finish_interrupted(marker, scvmm_id) if finished?(marker)

      row = client.get_scvmm_vm(id: scvmm_id)
      host = reconcile_host_uuid(row, host_expected: host_expected, vm_name: vm_name)
      result = client.finish_scvmm_vm(**finish_payload(row, scvmm_id, interfaces, settings))
      resource.remember_ids([result[:vm]])
      refuse_incomplete_finish!(scvmm_id, result)
      resource.reconcile_host_nics(host, result)
      vm_id = result.dig(:vm, :id).presence || row[:id].presence || scvmm_id
      write_finished(scvmm_id, vm_id: vm_id) if start_after
      client.start_scvmm_vm(id: vm_id, scvmm_id: scvmm_id) if start_after
      write_ready(scvmm_id, vm_id: vm_id)
      vm_id
    end

    def fail(scvmm_id, error:)
      write_failed(scvmm_id, error: error)
    end

    def ready_key(scvmm_id)
      prefix = ForemanHyperv::ScvmmJobReconciliation::SCVMM_FINISH_READY_PREFIX
      "#{prefix}#{resource.id}/#{scvmm_id.to_s.downcase}"
    end

    def read_ready(scvmm_id)
      Rails.cache.read(ready_key(scvmm_id))
    end

    def write_ready(scvmm_id, vm_id:)
      Rails.cache.write(ready_key(scvmm_id), { 'vm_id' => vm_id, 'state' => 'ready' },
                        expires_in: ForemanHyperv::ScvmmJobReconciliation::SCVMM_FINISH_READY_TTL)
    end

    def write_finished(scvmm_id, vm_id:)
      Rails.cache.write(ready_key(scvmm_id), { 'vm_id' => vm_id, 'state' => 'finished' },
                        expires_in: ForemanHyperv::ScvmmJobReconciliation::SCVMM_FINISH_READY_TTL)
    end

    def write_failed(scvmm_id, error:)
      Rails.cache.write(ready_key(scvmm_id), { 'state' => 'failed', 'error' => error },
                        expires_in: ForemanHyperv::ScvmmJobReconciliation::SCVMM_FINISH_READY_TTL)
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
                format(_(ForemanHyperv::ScvmmJobReconciliation::HOST_MISSING_REFUSAL),
                       name: ForemanHyperv::Text.sanitize(vm_name),
                       scvmm_id: ForemanHyperv::Text.sanitize(row[:scvmm_id]))
        end

        resource.logger.warn "Hyperv #{resource.name}: no committed host matched " \
                             "#{ForemanHyperv::Text.sanitize(vmid)} after SCVMM job wait; " \
                             'UUID/NIC reconciliation skipped'
        return nil
      end
      resource.write_bootdisk_alias(vmid, row[:scvmm_id]) if row[:scvmm_id].present?
      return host if host.uuid.to_s.casecmp(vmid.to_s).zero?

      host.update_column(:uuid, vmid) # rubocop:disable Rails/SkipsModelValidations -- identity correction
      resource.logger.info "Hyperv #{resource.name}: reconciled a machine's uuid to its " \
                           'materialized VMId after the job wait'
      host
    end

    def find_committed_host(vmid, scvmm_id)
      candidates = host_uuid_candidates(vmid, scvmm_id)
      return nil if candidates.empty?

      attempts = ForemanHyperv::ScvmmJobReconciliation::SCVMM_HOST_COMMIT_ATTEMPTS
      interval = ForemanHyperv::ScvmmJobReconciliation::SCVMM_HOST_COMMIT_INTERVAL
      attempts.times do |attempt|
        host = find_host_by_uuid(candidates)
        return host if host
        break if attempt + 1 >= attempts

        sleep interval
      end
      nil
    end

    def refuse_incomplete_finish!(scvmm_id, result)
      return if result[:completed]

      details = finish_failure_details(result)
      resource.logger.warn "Hyperv #{resource.name}: the SCVMM post-create finish did not complete: #{details}"
      write_failed(scvmm_id, error: details)
      refusal = ForemanHyperv::ScvmmJobReconciliation::SCVMM_FINISH_INCOMPLETE_REFUSAL
      raise Foreman::Exception, format(_(refusal), details: details)
    end

    def finish_failure_details(result)
      step = Array(result[:steps]).find { |entry| entry[:result].to_s == 'failed' }
      return 'the finisher reported an incomplete run with no failed step named' unless step

      label = step[:target].presence ? "#{step[:name]} (#{step[:target]})" : step[:name]
      ForemanHyperv::Text.sanitize("#{label}: #{step[:message]}".truncate(500))
    end

    def finish_payload(row, scvmm_id, interfaces, settings)
      {
        id: row[:id].presence || scvmm_id,
        scvmm_id: row[:scvmm_id].presence || scvmm_id,
        network_adapters: finish_adapter_rows(interfaces)
      }.merge(settings.compact)
    end

    private

    attr_reader :resource

    def client
      resource.client
    end

    def finish_interrupted(marker, scvmm_id)
      vm_id = marker['vm_id']
      client.start_scvmm_vm(id: vm_id, scvmm_id: scvmm_id)
      write_ready(scvmm_id, vm_id: vm_id)
      vm_id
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
      resource.scvmm_compose_nic_children(rows).each_with_index.map do |(child, position), index|
        compute = resource.scvmm_nic_compute(rows[position])
        {
          index: index,
          mac_address: child[:mac_address],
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
