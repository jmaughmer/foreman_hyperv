# frozen_string_literal: true

module ForemanHyperv
  # The SCVMM disk surface: the create's disk children, the save path's
  # add/remove/resize walk, and the refusals each rides. The lifecycle owns
  # the machine; this owns the disks' wire composition — the controller axis
  # and file name the cmdlet's parameter sets demand, the storage
  # classification that governs them, and the online expand: the one knob a
  # persisted disk may change (SCVMM never shrinks a virtual disk).
  module ScvmmDisks
    extend ActiveSupport::Concern

    BYTES_PER_GIB = 1_073_741_824

    VOLUME_REFUSAL =
      N_('An SCVMM disk must name the bus, the lun, and the disk\'s name (missing: %<keys>s); ' \
         'nothing was asked of the SCVMM server and nothing was created.')
    STORAGE_CLASSIFICATION_NO_DISK_REFUSAL =
      N_('A storage classification governs the machine\'s disks: the create named one but carries no ' \
         'disk for it to govern. Nothing was asked of the SCVMM server and nothing was created.')
    DISK_SHRINK_REFUSAL =
      N_('Shrinking an SCVMM virtual disk is not supported.')
    DISK_EXPAND_GIB_REFUSAL =
      N_('SCVMM disk expansion requires a whole GiB size.')
    DISK_IDENTITY_REFUSAL =
      N_('The disk the edit names is not on the machine: a drive the SCVMM server does not carry ' \
         'cannot be resized, and nothing was asked of it.')

    protected

    # The create's disk gate: a row must name the bus, lun, path, and name the
    # wire demands — a half-composed disk is refused, not invented. A storage
    # classification with no disk to govern refuses too.
    def scvmm_validate_volumes(attr)
      volumes = nested_attributes_for :volumes, attr[:volumes_attributes]
      volumes.reject! { |volume| volume[:_destroy] == '1' || volume[:_delete] == '1' }
      if attr[:storage_classification_id].present? && volumes.empty?
        raise ForemanHyperv::OperationRefused, format(_(STORAGE_CLASSIFICATION_NO_DISK_REFUSAL))
      end

      volumes.each do |volume|
        # The disk's path is optional: a blank inherits the machine's own
        # placement (the create's disk child falls back to the machine's path).
        missing = %i[bus lun name].reject { |key| volume[key].present? }
        next if missing.empty?

        raise ForemanHyperv::OperationRefused, format(_(VOLUME_REFUSAL), keys: missing.join(', '))
      end
      volumes
    end

    private

    # The create's disk children: the wire's full composition — the controller
    # axis, the switch, the file name, the size, and the classification that
    # governs the disk (fog resolves it, validates the size, and appends the
    # .vhdx the file name lacks).
    def scvmm_compose_disk_children(volumes, attr)
      classification = attr[:storage_classification_id].presence
      volumes.map do |volume|
        { path: volume[:path].presence, size: volume[:size].presence, bus: volume[:bus], lun: volume[:lun],
          controller_type: volume[:controller_type].presence, file_name: volume[:name].presence,
          storage_classification: classification }.compact
      end
    end

    # The save-path disk edit: removals take the drive by its SCVMM identity;
    # new rows carry the wire's full composition; a persisted row whose size
    # grew rides the expand verb.
    def scvmm_update_volumes(vm, attr)
      volumes = nested_attributes_for :volumes, attr[:volumes_attributes]
      drives = nil
      volumes.each do |volume|
        identity = volume[:identity].presence || volume[:id]
        if volume[:_destroy] == '1' || volume[:_delete] == '1'
          client.remove_scvmm_vm_hard_disk_drive(id: scvmm_wire_id(vm), hard_disk_drive_id: identity) if identity
          next
        end

        if identity.present?
          drives ||= vm.hard_drives
          scvmm_resize_drive(vm, identity, volume, drives) if volume[:size].present?
          next
        end

        # The disk's path is optional here too: a blank inherits the
        # machine's own placement (the add verb carries no -Path without one).
        missing = %i[bus lun name].reject { |key| volume[key].present? }
        raise ForemanHyperv::OperationRefused, format(_(VOLUME_REFUSAL), keys: missing.join(', ')) unless missing.empty?

        client.add_scvmm_vm_hard_disk_drive(id: scvmm_wire_id(vm), bus: volume[:bus], lun: volume[:lun],
                                            controller_type: volume[:controller_type], path: volume[:path],
                                            file_name: volume[:name], size: volume[:size],
                                            storage_classification: attr[:storage_classification_id].presence)
      end
    end

    # The online expand (the D2 decision): the drive's own size is the comparison, the
    # whole-GiB bound is the wire's unit, and a shrink refuses. An unchanged
    # size is a no-op — the form re-submits the disk's current size on every
    # save, and the wire pays no read for it.
    def scvmm_resize_drive(vm, identity, volume, drives)
      new_bytes = volume[:size].to_i
      drive = drives.find { |hd| hd.id.to_s.casecmp(identity.to_s).zero? }
      raise ForemanHyperv::OperationRefused, _(DISK_IDENTITY_REFUSAL) unless drive

      current_bytes = drive.size.to_i
      return if new_bytes == current_bytes
      raise ForemanHyperv::OperationRefused, _(DISK_SHRINK_REFUSAL) if new_bytes < current_bytes
      raise ForemanHyperv::OperationRefused, _(DISK_EXPAND_GIB_REFUSAL) unless (new_bytes % BYTES_PER_GIB).zero?

      client.expand_scvmm_vm_hard_disk_drive(id: scvmm_wire_id(vm), scvmm_id: vm.scvmm_id,
                                             hard_disk_drive_id: identity, size: new_bytes)
    end
  end
end
