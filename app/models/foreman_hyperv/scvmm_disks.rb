# frozen_string_literal: true

module ForemanHyperv
  # The SCVMM disk rows: the create's disk children, the add, remove and expand
  # rows of an edit, and the refusals of both. ScvmmDeviceEdits sends an edit's
  # rows in one call. A disk can grow, never shrink.
  module ScvmmDisks
    extend ActiveSupport::Concern

    BYTES_PER_GIB = 1_073_741_824

    VOLUME_REFUSAL =
      N_('An SCVMM disk must name the bus, the lun, and the disk\'s name (missing: %{keys}); ' \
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
        volume_disk_type(volume[:disk_type])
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
          disk_type: volume[:disk_type].presence, storage_classification: classification }.compact
      end
    end

    # One row per disk that changes. An unchanged size is no change (the form
    # sends every disk's current size on each save), and neither is the removal
    # of a disk that is already gone.
    def scvmm_drive_edits(volumes, drives)
      volumes.filter_map do |volume|
        identity = scvmm_drive_identity(volume)
        drive = drives.find { |row| row[:id].to_s.casecmp(identity.to_s).zero? }
        if scvmm_marked_for_removal?(volume)
          { action: 'remove', hard_disk_drive_id: identity } if drive
        elsif identity
          scvmm_drive_expansion(identity, volume, drive) if volume[:size].present?
        else
          scvmm_drive_addition(volume)
        end
      end
    end

    def scvmm_drive_identity(volume)
      volume[:identity].presence || volume[:id].presence
    end

    def scvmm_drive_expansion(identity, volume, drive)
      requested_bytes = volume[:size].to_i
      raise ForemanHyperv::OperationRefused, _(DISK_IDENTITY_REFUSAL) unless drive

      current_bytes = drive[:size].to_i
      return if requested_bytes == current_bytes
      raise ForemanHyperv::OperationRefused, _(DISK_SHRINK_REFUSAL) if requested_bytes < current_bytes

      new_bytes = scvmm_expansion_size_bytes(volume)
      return if new_bytes == current_bytes
      raise ForemanHyperv::OperationRefused, _(DISK_EXPAND_GIB_REFUSAL) unless (new_bytes % BYTES_PER_GIB).zero?

      { action: 'expand', hard_disk_drive_id: identity, size: new_bytes }
    end

    def scvmm_expansion_size_bytes(volume)
      bytes = volume[:size].to_i
      return bytes if volume[:size_mb].blank? || !bytes.positive?

      ((bytes + BYTES_PER_GIB - 1) / BYTES_PER_GIB) * BYTES_PER_GIB
    end

    # The path is optional: without one the disk goes beside the machine's own.
    def scvmm_drive_addition(volume)
      volume_disk_type(volume[:disk_type])
      missing = %i[bus lun name].reject { |key| volume[key].present? }
      raise ForemanHyperv::OperationRefused, format(_(VOLUME_REFUSAL), keys: missing.join(', ')) unless missing.empty?

      { action: 'add', bus: volume[:bus], lun: volume[:lun], controller_type: volume[:controller_type],
        path: volume[:path], file_name: volume[:name], size: volume[:size], disk_type: volume[:disk_type].presence }
    end
  end
end
