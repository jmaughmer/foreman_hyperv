# frozen_string_literal: true

module ForemanHyperv
  class VMMigrate < ::Actions::EntryAction
    def plan(compute_resource_id, vm_uuid, destination_host, placement_path = nil)
      plan_self(
        compute_resource_id: compute_resource_id,
        vm_uuid: vm_uuid,
        destination_host: destination_host,
        placement_path: placement_path
      )
    end

    def run
      resource = ComputeResource.find(input[:compute_resource_id])
      resource.migrate_vm(input[:vm_uuid],
                          destination_host: input[:destination_host],
                          path: input[:placement_path])
      resource.invalidate_power_window if resource.respond_to?(:invalidate_power_window)
    end

    def humanized_name
      _('Migrate Hyper-V virtual machine')
    end
  end
end
