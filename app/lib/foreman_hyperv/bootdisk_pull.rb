# frozen_string_literal: true

module ForemanHyperv
  # Pulls a staged boot-disk ISO, mounts it and applies the deferred power step;
  # all ride facts come from the cache ticket, which it clears.
  class BootdiskPull < ::Actions::Base
    def plan(cr_id, ticket_key)
      # plan_self is what puts a RUN step in the execution plan. An override
      # that only stores the input — as this did — leaves the plan with meta
      # steps alone: the task "succeeds" in milliseconds having transferred
      # nothing (measured live across four rides).
      plan_self(cr_id: cr_id, ticket_key: ticket_key)
    end

    def run
      compute = ::ComputeResource.unscoped.find(input[:cr_id])
      output[:transferred] = compute.bootdisk_finish_pull(input[:ticket_key])
    ensure
      ForemanHyperv::ClientRegistry.close_all
    end

    def humanized_name
      N_('Transfer boot disk image to the Hyper-V host')
    end

    def humanized_input
      format(_('boot disk transfer for compute resource %<cr_id>s'), cr_id: input[:cr_id])
    end
  end
end
