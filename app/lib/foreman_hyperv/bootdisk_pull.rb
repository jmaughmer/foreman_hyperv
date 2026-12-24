# frozen_string_literal: true

module ForemanHyperv
  # Pulls a staged boot-disk ISO, mounts it and applies the deferred power step;
  # all ride facts come from the cache ticket, which it clears.
  class BootdiskPull < ::Actions::Base
    def plan(cr_id, ticket_key, claim_token = nil)
      # plan_self is what puts a RUN step in the execution plan. An override
      # that only stores the input leaves the plan with meta steps alone: the
      # task "succeeds" in milliseconds having transferred nothing.
      inputs = { cr_id: cr_id, ticket_key: ticket_key }
      inputs[:claim_token] = claim_token if claim_token
      plan_self(**inputs)
    end

    def run
      compute = ::ComputeResource.unscoped.find(input[:cr_id])
      output[:transferred] = if input[:claim_token].present?
                               compute.bootdisk_finish_pull(input[:ticket_key], input[:claim_token])
                             else
                               compute.bootdisk_finish_pull(input[:ticket_key])
                             end
    ensure
      ForemanHyperv::ClientRegistry.close_all
    end

    def humanized_name
      _('Transfer boot disk image to the Hyper-V host')
    end

    def humanized_input
      format(_('boot disk transfer for compute resource %{cr_id}'), cr_id: input[:cr_id])
    end
  end
end
