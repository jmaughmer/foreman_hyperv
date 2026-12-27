# frozen_string_literal: true

module ForemanHyperv
  # The adapter and disk changes of one SCVMM edit: at most one read of the
  # machine, then every refusal, then one fog call that makes all the changes.
  # ScvmmNics and ScvmmDisks build the rows.
  module ScvmmDeviceEdits
    extend ActiveSupport::Concern

    SCVMM_DEVICE_EDIT_INCOMPLETE_REFUSAL =
      N_('The SCVMM machine\'s network adapters and disks were not all updated: %{details}. Every change ' \
         'before the failed step is already on the machine, and no change after it was made. Correct the ' \
         'cause, then open the host again and compare it with the machine before you save.')

    private

    # Called before the save writes anything, so a refused row changes nothing.
    def scvmm_device_edit_rows(vm, attr)
      interfaces = nested_attributes_for :interfaces, attr[:interfaces_attributes]
      volumes = nested_attributes_for :volumes, attr[:volumes_attributes]
      summary = scvmm_device_summary(vm, interfaces, volumes)
      adapters = scvmm_nics.edits(vm, interfaces, Array(summary[:network_adapters]))
      drives = scvmm_drive_edits(volumes, Array(summary[:hard_drives]))
      added = drives.any? { |row| row[:action] == 'add' }

      { network_adapters: adapters, hard_drives: drives,
        storage_classification: (attr[:storage_classification_id].presence if added) }
    end

    # Only a row that names an existing adapter or disk needs the read.
    def scvmm_device_summary(vm, interfaces, volumes)
      needed = interfaces.any? { |iface| ForemanHyperv::ScvmmNics.settings(iface)[:identity].present? } ||
               volumes.any? { |volume| scvmm_drive_identity(volume) }
      needed ? client.get_scvmm_vm_display_summary(**scvmm_vm_ref(vm)) : {}
    end

    def scvmm_apply_device_edits(vm, devices)
      return if devices[:network_adapters].empty? && devices[:hard_drives].empty?

      result = client.edit_scvmm_vm_devices(**scvmm_vm_ref(vm), **devices)
      if result[:completed]
        vm.scvmm_written_adapters = result[:network_adapters]
        return
      end

      details = scvmm_job_completion.finish_failure_details(result)
      logger.warn "Hyperv #{name}: the SCVMM device edit did not complete: #{details}"
      raise ForemanHyperv::OperationRefused, format(_(SCVMM_DEVICE_EDIT_INCOMPLETE_REFUSAL), details: details)
    end

    def scvmm_marked_for_removal?(row)
      row[:_destroy] == '1' || row[:_delete] == '1'
    end
  end
end
