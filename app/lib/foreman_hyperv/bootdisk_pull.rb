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
      plan_self(cr_id: cr_id, ticket_key: ticket_key, claim_token: claim_token)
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
      compute_resource.bootdisk_wait_state(input[:ticket_key], input[:claim_token], external_task)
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
  end
end
