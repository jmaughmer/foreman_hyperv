# frozen_string_literal: true

module ForemanHyperv
  # Finder routing, bootdisk ride stand-in, power-window lazy route proxy,
  # and Foreman core's ActiveRecord::RecordNotFound miss contract.
  module VMFinder
    extend ActiveSupport::Concern

    def find_vm_by_uuid(uuid)
      ForemanHyperv::InputValidation.validate_id!(uuid)
      machine = bootdisk_ride_machine(uuid)
      return machine if machine
      return ForemanHyperv::StatusMachine.new(self, uuid) if ForemanHyperv::StatusWindow.open?

      node = cluster_route_identity(uuid)
      return ForemanHyperv::ClusterRoutedMachine.new(self, uuid, node) if node && ForemanHyperv::PowerWindow.open?

      core_miss_contract { node ? read_routed_vm(uuid, node) : find_real_vm_by_uuid(uuid) }
    end

    # Direct host read used by bootdisk steps and proxies, bypassing stand-ins.
    def find_real_vm_by_uuid(uuid)
      ForemanHyperv::InputValidation.validate_id!(uuid)
      find_vm_by_uuid_core(uuid)
    rescue ActiveRecord::RecordNotFound, Fog::Errors::NotFound, Fog::Hyperv::Errors::PSError => e
      vm_from_cluster_owner(uuid) || vm_on_another_node(uuid) || raise(e)
    end

    # Always reads the real machine before mutations; misses fail if a node went unanswered.
    def find_vm_for_change(uuid)
      ForemanHyperv::InputValidation.validate_id!(uuid)
      node = cluster_route_identity(uuid)
      node ? read_routed_vm(uuid, node) : find_real_vm_by_uuid(uuid)
    rescue ActiveRecord::RecordNotFound, Fog::Errors::NotFound
      refuse_unfinished_search!(uuid)
      raise
    end

    private

    def bootdisk_ride_machine(uuid)
      return bootdisk_ride.machine_proxy(uuid) if bootdisk_ride.respond_to?(:machine_proxy)

      ForemanHyperv::BootdiskRideMachine.new(self, uuid) if live_bootdisk_ticket(uuid)
    end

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
