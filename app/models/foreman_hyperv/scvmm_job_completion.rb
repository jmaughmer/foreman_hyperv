# frozen_string_literal: true

module ForemanHyperv
  # The completion boundary used by Dynflow. Reconciliation and cache writes stay with the
  # compute-resource concerns; this object owns the ordered finish and its retry marker.
  class ScvmmJobCompletion
    def initialize(compute_resource)
      @compute_resource = compute_resource
    end

    # rubocop:disable-next Metrics/ParameterLists -- the Dynflow input names each completion field
    def finish(scvmm_id, start_after:, interfaces:, host_expected:, vm_name:, settings: {})
      marker = compute_resource.scvmm_finish_read_ready(scvmm_id)
      return marker['vm_id'] if ready?(marker)

      row = client.get_scvmm_vm(id: scvmm_id)
      host = compute_resource.send(:scvmm_reconcile_host_uuid, row,
                                   host_expected: host_expected, vm_name: vm_name)
      result = client.finish_scvmm_vm(
        **compute_resource.send(:scvmm_finish_payload, row, scvmm_id, interfaces, settings)
      )
      compute_resource.send(:scvmm_remember_ids, [result[:vm]])
      compute_resource.send(:scvmm_refuse_incomplete_finish!, scvmm_id, result)
      compute_resource.send(:scvmm_reconcile_host_nics, host, result)
      vm_id = result.dig(:vm, :id).presence || row[:id].presence || scvmm_id
      client.start_scvmm_vm(id: vm_id, scvmm_id: scvmm_id) if start_after
      compute_resource.scvmm_finish_write_ready(scvmm_id, vm_id: vm_id)
      vm_id
    end

    def fail(scvmm_id, error:)
      compute_resource.scvmm_finish_write_failed(scvmm_id, error: error)
    end

    def host_for_wait(scvmm_id)
      compute_resource.scvmm_host_for_wait(scvmm_id)
    end

    def error_details(job)
      compute_resource.scvmm_job_error_details(job)
    end

    private

    attr_reader :compute_resource

    def client
      compute_resource.client
    end

    def ready?(marker)
      marker.is_a?(Hash) && marker['state'] == 'ready'
    end
  end
end
