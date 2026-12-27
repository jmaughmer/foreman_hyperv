# frozen_string_literal: true

module ForemanHyperv
  # Schedules SCVMM job waits and exposes the completion boundary to callers.
  module ScvmmJobReconciliation
    extend ActiveSupport::Concern

    SCVMM_FINISH_READY_PREFIX = 'foreman_hyperv/scvmm-finish-ready/'
    SCVMM_FINISH_READY_TTL = 1.hour

    SCVMM_HOST_COMMIT_ATTEMPTS = 5
    SCVMM_HOST_COMMIT_INTERVAL = 1

    INDETERMINATE_REFUSAL =
      N_('The SCVMM create ended indeterminate: the job %{job} is tracked but no virtual ' \
         'machine has materialized. Nothing was torn down — the job\'s outcome is the operator\'s to check.')
    INDETERMINATE_NO_JOB_REFUSAL =
      N_('The SCVMM create ended indeterminate: the create answered neither a virtual machine nor ' \
         'a job to track. Nothing was torn down — the SCVMM server\'s state is the operator\'s to check.')

    HOST_MISSING_REFUSAL =
      N_('The SCVMM create job finished, but no Foreman host for the machine %{name} ' \
         '(SCVMM id %{scvmm_id}) could be found to reconcile its identity and network. ' \
         'The machine was not powered on; the job\'s outcome and the host record are ' \
         'the operator\'s to check.')

    SCVMM_FINISH_INCOMPLETE_REFUSAL =
      N_('The SCVMM post-create finish did not complete: %{details}. Whatever succeeded ' \
         'before the failed step is already on the machine; the host\'s edit or the VMM ' \
         'console finishes the rest.')

    def scvmm_job_completion
      @scvmm_job_completion ||= ForemanHyperv::ScvmmJobCompletion.new(self)
    end

    def scvmm_finish_ready_key(scvmm_id)
      scvmm_job_completion.ready_key(scvmm_id)
    end

    def scvmm_finish_read_ready(scvmm_id)
      scvmm_job_completion.read_ready(scvmm_id)
    end

    def scvmm_finish_write_ready(scvmm_id, vm_id:)
      scvmm_job_completion.write_ready(scvmm_id, vm_id: vm_id)
    end

    def scvmm_finish_write_failed(scvmm_id, error:)
      scvmm_job_completion.write_failed(scvmm_id, error: error)
    end

    def scvmm_reconcile_host_uuid(row, host_expected:, vm_name:)
      scvmm_job_completion.reconcile_host_uuid(row, host_expected: host_expected, vm_name: vm_name)
    end

    def scvmm_host_for_wait(scvmm_id)
      scvmm_job_completion.host_for_wait(scvmm_id)
    end

    def scvmm_job_error_details(job)
      scvmm_job_completion.error_details(job)
    end

    def scvmm_finish_failure_details(result)
      scvmm_job_completion.finish_failure_details(result)
    end

    # The wait input carries the post-create settings because New-SCVirtualMachine cannot set them.
    # rubocop:disable-next Metrics/ParameterLists -- the wait's frozen input vocabulary names each field
    def scvmm_schedule_job_wait(row, job, start, interfaces, host_expected, attr)
      ForemanTasks.async_task(
        ForemanHyperv::ScvmmJobWait,
        compute_resource_id: id, job_id: job[:id], scvmm_id: row[:scvmm_id].presence || row[:id],
        vm_name: row[:name], deadline_at: Time.now.to_i + effective_scvmm_job_timeout,
        host_expected: host_expected, start_after: start, interfaces: interfaces,
        post_create_payload: scvmm_post_create_payload(attr)
      )
    end

    def scvmm_post_create_payload(attr)
      {
        cloud: attr[:cloud_id].presence,
        highly_available: scvmm_tri_state(attr[:highly_available]),
        preferred_owners: scvmm_owner_list(attr[:preferred_owners]).presence,
        tpm_enabled: scvmm_tpm_create_value(attr)
      }.compact
    end

    private

    def scvmm_indeterminate_create(job)
      message = job ? format(_(INDETERMINATE_REFUSAL), job: job[:id]) : format(_(INDETERMINATE_NO_JOB_REFUSAL))
      raise StrandIndeterminate, message
    end
  end
end
