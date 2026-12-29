# frozen_string_literal: true

module ForemanHyperv
  # Lists the checkpoints of a machine and removes one. The display read counts them, so a
  # machine without any costs no extra call.
  module VMCheckpoints
    def vm_checkpoints(vm)
      if scvmm_management?
        client.get_scvmm_vm_checkpoints(id: vm.id, scvmm_id: vm.scvmm_id)
      else
        vm.service.get_vm_checkpoints(vm_id: vm.id, computer_name: vm.computer_name)
      end
    end

    # Answers the machine.
    def remove_vm_checkpoint(uuid, checkpoint_id)
      ForemanHyperv::InputValidation.validate_id!(uuid)
      ForemanHyperv::InputValidation.validate_id!(checkpoint_id)
      # The change acts on the real machine, never a stand-in: the removal
      # needs the machine's own service and its hosting node.
      vm = find_vm_for_change(uuid)
      if scvmm_management?
        client.remove_scvmm_vm_checkpoint(id: vm.id, checkpoint_id: checkpoint_id, scvmm_id: vm.scvmm_id)
      else
        vm.service.remove_vm_checkpoint(vm_id: vm.id, id: checkpoint_id, computer_name: vm.computer_name)
      end
      vm
    end
  end
end
