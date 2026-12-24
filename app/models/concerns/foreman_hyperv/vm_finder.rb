# frozen_string_literal: true

module ForemanHyperv
  # Finder routing, bootdisk ride stand-in, power-window lazy route proxy,
  # and Foreman core's ActiveRecord::RecordNotFound miss contract.
  #
  # The core read rides ComputeResource's own method — an include-time alias
  # would depend on which module installed over find_vm_by_uuid first.
  module VMFinder
    extend ActiveSupport::Concern

    def find_vm_by_uuid(uuid)
      ForemanHyperv::InputValidation.validate_id!(uuid)
      # A live ride answers every caller (its start defers, and task liveness bounds
      # it); the status window answers the badge's timeout span from the fleet
      # snapshot — one read per fleet, never per machine, in every mode; a warm
      # route answers lazily only inside PowerManager::Virt's 15 s constructor.
      machine = bootdisk_ride_machine(uuid)
      return machine if machine
      return ForemanHyperv::StatusMachine.new(self, uuid) if ForemanHyperv::StatusWindow.open?

      node = cluster_route_identity(uuid)
      return ForemanHyperv::ClusterRoutedMachine.new(self, uuid, node) if node && ForemanHyperv::PowerWindow.open?

      core_miss_contract { node ? read_routed_vm(uuid, node) : find_real_vm_by_uuid(uuid) }
    end

    # The node read itself: the ride's own steps and the ride's stand-in
    # decide on this real read, never on the claim.
    def find_real_vm_by_uuid(uuid)
      ForemanHyperv::InputValidation.validate_id!(uuid)
      find_vm_by_uuid_core(uuid)
    rescue ActiveRecord::RecordNotFound, Fog::Errors::NotFound, Fog::Hyperv::Errors::PSError => e
      vm_from_cluster_owner(uuid) || vm_on_another_node(uuid) || raise(e)
    end

    # The machine a change acts on: always the real read, never a stand-in.
    # A miss counts only when every node answered.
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
