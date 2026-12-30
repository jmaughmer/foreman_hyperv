# frozen_string_literal: true

module ForemanHyperv
  # Waits for the machine without holding a worker, then pulls a staged boot-disk ISO, mounts it
  # and applies the deferred power step. Everything it needs is in the cached ticket, which it clears.
  class BootdiskPull < ::Actions::Base
    include ::Dynflow::Action::Polling

    POLL_INTERVALS = [5, 5, 10].freeze

    def plan(cr_id, ticket_key, claim_token)
      # plan_self is what puts a RUN step in the execution plan. An override
      # that only stores the input leaves the plan with meta steps alone: the
      # task "succeeds" in milliseconds having transferred nothing.
      planned_input = { cr_id: cr_id, ticket_key: ticket_key, claim_token: claim_token }
      planned_input.merge!(planned_job_snapshot(cr_id, ticket_key, claim_token))
      plan_self(planned_input)
    end

    def run(event = nil)
      @compute_resource = nil
      super
      return unless done?

      output[:transferred] = compute_resource.bootdisk_finish_pull(input[:ticket_key], input[:claim_token])
    ensure
      ForemanHyperv::ClientRegistry.close_all
    end

    def done?
      external_task.present? && external_task['state'] == 'ended'
    end

    def invoke_external_task
      compute_resource.bootdisk_wait_state(input[:ticket_key], input[:claim_token], wait_state)
    end
    alias poll_external_task invoke_external_task

    def poll_intervals
      POLL_INTERVALS
    end

    def attempts_before_next_interval
      1
    end

    def humanized_name
      _('Transfer boot disk image to the Hyper-V host')
    end

    def humanized_input
      format(_('boot disk transfer for compute resource %{cr_id}'), cr_id: input[:cr_id])
    end

    private

    def compute_resource
      @compute_resource ||= ::ComputeResource.unscoped.find(input[:cr_id])
    end

    # Freeze one marker's job identity and absolute deadline in the task. The
    # ticket retains both when the marker has expired or describes a terminal state.
    def planned_job_snapshot(cr_id, ticket_key, claim_token)
      resource = ::ComputeResource.unscoped.find(cr_id)
      return {} unless resource.respond_to?(:scvmm_management?) && resource.scvmm_management?

      ticket = resource.bootdisk_ride.claimed(ticket_key, claim_token)
      return {} unless ticket

      scvmm_id = resource.bootdisk_ride.canonical_id(ticket[:scvmm_id].presence || ticket[:vm_id])
      marker = resource.scvmm_job_completion.marker_snapshot(scvmm_id)
      job_id = ticket[:job_id]
      # The job may not have written a pending marker when the ticket was
      # handed off. A later terminal marker still authenticates the wait;
      # the handoff's own terminal snapshot remains stale.
      handoff_terminal = ticket[:handoff_terminal]
      stale_terminal = handoff_terminal && marker['state'] == handoff_terminal['state'] &&
                       marker['job_id'].to_s == handoff_terminal['job_id'].to_s
      job_id ||= marker['job_id'] if marker['job_id'].present? && !stale_terminal
      matching_marker = job_id.present? && marker['job_id'].to_s == job_id.to_s
      deadline_at = matching_marker ? marker['deadline_at'] : ticket[:deadline_at]
      { deadline_at: deadline_at, job_id: job_id }.compact
    rescue StandardError
      {}
    end

    def wait_state
      state = (external_task || {}).dup
      state['deadline_at'] = input[:deadline_at] if input[:deadline_at]
      state['job_id'] = input[:job_id] if input[:job_id]
      state
    end
  end
end
