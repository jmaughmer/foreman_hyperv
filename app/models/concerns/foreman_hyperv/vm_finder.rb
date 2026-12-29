# frozen_string_literal: true

module ForemanHyperv
  # Finds a machine. During a boot disk transfer or a power read of the Hosts page it answers a
  # stand-in that reads nothing. A missing machine raises ActiveRecord::RecordNotFound.
  module VMFinder
    extend ActiveSupport::Concern

    def direct_find_vm_by_uuid(uuid)
      ForemanHyperv::InputValidation.validate_id!(uuid)
      machine = bootdisk_ride.machine_proxy(uuid)
      return machine if machine
      return ForemanHyperv::StatusMachine.new(self, uuid) if ForemanHyperv::StatusWindow.open?

      node = cluster_route_identity(uuid)
      return ForemanHyperv::ClusterRoutedMachine.new(self, uuid, node) if node && ForemanHyperv::PowerWindow.open?

      core_miss_contract { node ? read_routed_vm(uuid, node) : find_real_vm_by_uuid(uuid) }
    end

    def direct_find_real_vm_by_uuid(uuid)
      ForemanHyperv::InputValidation.validate_id!(uuid)
      find_vm_by_uuid_core(uuid)
    rescue ActiveRecord::RecordNotFound, Fog::Errors::NotFound, Fog::Hyperv::Errors::PSError => e
      vm_from_cluster_owner(uuid) || vm_on_another_node(uuid) || raise(e)
    end

    # A miss is refused when a node did not answer the search.
    def direct_find_vm_for_change(uuid)
      ForemanHyperv::InputValidation.validate_id!(uuid)
      node = cluster_route_identity(uuid)
      node ? read_routed_vm(uuid, node) : find_real_vm_by_uuid(uuid)
    rescue ActiveRecord::RecordNotFound, Fog::Errors::NotFound
      refuse_unfinished_search!(uuid)
      raise
    end

    private

    def find_vm_by_uuid_core(uuid)
      ::ComputeResource.instance_method(:find_vm_by_uuid).bind_call(self, uuid)
    end

    def core_miss_contract
      yield
    rescue Fog::Errors::NotFound => e
      raise ActiveRecord::RecordNotFound, e.message
    end
  end
end
