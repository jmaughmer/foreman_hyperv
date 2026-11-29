# frozen_string_literal: true

module ForemanHyperv
  # W3 option B's background half: iso_upload staged the oversized ISO and
  # claimed the ride in Rails.cache, and this task pulls it, mounts it, and
  # applies the power step the build queue deferred. All the ride facts come
  # from the cache ticket (which it clears), so a retried task after a
  # finished ride simply does nothing.
  class BootdiskPull < ::Actions::Base
    def plan(cr_id, ticket_key)
      input.update(cr_id: cr_id, ticket_key: ticket_key)
    end

    def run
      compute = ::ComputeResource.unscoped.find(input[:cr_id])
      output[:transferred] = compute.bootdisk_finish_pull(input[:ticket_key])
    ensure
      # A task runs outside any web request, so nothing else closes the clients
      # it dialed: the pull's shells end with the task, success or failure.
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
