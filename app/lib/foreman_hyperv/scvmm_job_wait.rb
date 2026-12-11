# frozen_string_literal: true

module ForemanHyperv
  # Finishes an SCVMM create whose job outlived the compound create's bounded
  # sync window: polls the job, reconciles the machine's identity, refreshes
  # its metadata, and runs the deferred power-on. The shape is BootdiskPull's
  # exact one — plan_self puts the RUN step in the plan, and the clients the
  # run dials close with it.
  class ScvmmJobWait < ::Actions::Base
    def plan(cr_id, scvmm_id, job_id, start_after, interfaces = [])
      # plan_self is what puts a RUN step in the execution plan (the comment
      # BootdiskPull carries applies verbatim: an input-only override leaves
      # the task "succeeding" in milliseconds having polled nothing).
      # The grant-bearing NIC rows ride the input for the finisher.
      plan_self(cr_id: cr_id, scvmm_id: scvmm_id, job_id: job_id,
                start_after: start_after, interfaces: interfaces)
    end

    def run
      compute = ::ComputeResource.unscoped.find(input[:cr_id])
      output[:result] = compute.scvmm_finish_job_wait(input[:scvmm_id], input[:job_id],
                                                      start_after: Foreman::Cast.to_bool(input[:start_after]),
                                                      interfaces: input[:interfaces])
    ensure
      ForemanHyperv::ClientRegistry.close_all
    end

    def humanized_name
      _('Wait for the SCVMM job to finish')
    end

    def humanized_input
      format(_('SCVMM job %<job>s for compute resource %<cr_id>s'), job: input[:job_id], cr_id: input[:cr_id])
    end
  end
end
