# frozen_string_literal: true

module ForemanHyperv
  # Pulls a staged boot-disk ISO, mounts it and applies the deferred power step;
  # all ride facts come from the cache ticket, which it clears.
  class BootdiskPull < ::Actions::Base
    def plan(cr_id, ticket_key)
      input.update(cr_id: cr_id, ticket_key: ticket_key)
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
