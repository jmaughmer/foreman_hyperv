# frozen_string_literal: true

module ForemanHyperv
  # The completion boundary used by Dynflow. Reconciliation and cache writes stay with the
  # compute-resource concerns; this object owns the ordered finish and its retry marker.
  class ScvmmJobCompletion
    # Keeps the private reconciliation surface behind an explicit completion adapter.
    class ResourceAdapter
      def initialize(compute_resource)
        @compute_resource = compute_resource
      end

      def client
        compute_resource.client
      end

      def read_ready(scvmm_id)
        compute_resource.scvmm_finish_read_ready(scvmm_id)
      end

      def write_ready(scvmm_id, vm_id:)
        compute_resource.scvmm_finish_write_ready(scvmm_id, vm_id: vm_id)
      end

      def write_failed(scvmm_id, error:)
        compute_resource.scvmm_finish_write_failed(scvmm_id, error: error)
      end

      def host_for_wait(scvmm_id)
        compute_resource.scvmm_host_for_wait(scvmm_id)
      end

      def job_error_details(job)
        compute_resource.scvmm_job_error_details(job)
      end

      def reconcile_host_uuid(row, host_expected:, vm_name:)
        compute_resource.send(:scvmm_reconcile_host_uuid, row, host_expected: host_expected, vm_name: vm_name)
      end

      def finish_payload(row, scvmm_id, interfaces, settings)
        compute_resource.send(:scvmm_finish_payload, row, scvmm_id, interfaces, settings)
      end

      def remember_ids(rows)
        compute_resource.send(:scvmm_remember_ids, rows)
      end

      def refuse_incomplete_finish!(scvmm_id, result)
        compute_resource.send(:scvmm_refuse_incomplete_finish!, scvmm_id, result)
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

    # rubocop:disable-next Metrics/ParameterLists -- the Dynflow input names each completion field
    def finish(scvmm_id, start_after:, interfaces:, host_expected:, vm_name:, settings: {})
      marker = resource.read_ready(scvmm_id)
      return marker['vm_id'] if ready?(marker)

      row = client.get_scvmm_vm(id: scvmm_id)
      host = resource.reconcile_host_uuid(row, host_expected: host_expected, vm_name: vm_name)
      result = client.finish_scvmm_vm(
        **resource.finish_payload(row, scvmm_id, interfaces, settings)
      )
      resource.remember_ids([result[:vm]])
      resource.refuse_incomplete_finish!(scvmm_id, result)
      resource.reconcile_host_nics(host, result)
      vm_id = result.dig(:vm, :id).presence || row[:id].presence || scvmm_id
      client.start_scvmm_vm(id: vm_id, scvmm_id: scvmm_id) if start_after
      resource.write_ready(scvmm_id, vm_id: vm_id)
      vm_id
    end

    def fail(scvmm_id, error:)
      resource.write_failed(scvmm_id, error: error)
    end

    def host_for_wait(scvmm_id)
      resource.host_for_wait(scvmm_id)
    end

    def error_details(job)
      resource.job_error_details(job)
    end

    private

    attr_reader :resource

    def client
      resource.client
    end

    def ready?(marker)
      marker.is_a?(Hash) && marker['state'] == 'ready'
    end
  end
end
