# frozen_string_literal: true

module ForemanHyperv
  # foreman_bootdisk 22, the newest release for Foreman 3.14, attaches the ISO (1001) after core's
  # power-on (1000), never deletes it and ignores the chosen boot disk storage. Hyper-V refuses the
  # attach on a running machine, so its hosts get the steps of the later releases. Other providers
  # keep their own.
  module BootdiskLegacySeam
    def self.needed?
      defined?(::ForemanBootdisk::Orchestration::Compute) &&
        !::ForemanBootdisk::Orchestration::Compute.method_defined?(:setDeleteIsoImage)
    end

    def queue_bootdisk_compute
      return super unless provider == 'Hyper-V'
      return unless compute? && errors.empty?
      return unless provision_method == 'bootdisk'

      if (old.nil? || !old.build?) && build?
        queue_legacy_bootdisk_step(_('Generating ISO image for %s'), 5, :setGenerateIsoImage)
        queue_legacy_bootdisk_step(_('Upload ISO image to datastore for %s'), 6, :setIsoImage)
        queue_legacy_bootdisk_step(_('Attach ISO image to CDROM drive for %s'), 900, :setAttachIsoImage)
      elsif old&.build? && !build?
        queue_legacy_bootdisk_step(_('Detach ISO image from CDROM drive for %s'), 52, :setDetachIsoImage)
        queue_legacy_bootdisk_step(_('Delete ISO image for %s'), 53, :setDeleteIsoImage)
      end
      true
    end

    def bootdisk_upload_iso
      return super unless provider == 'Hyper-V'

      compute_resource.iso_upload(bootdisk_isofile, uuid, storage_id: legacy_bootdisk_storage)
    end

    def bootdisk_attach_iso
      return super unless provider == 'Hyper-V'

      compute_resource.iso_attach(File.basename(bootdisk_isofile), uuid, storage_id: legacy_bootdisk_storage)
    end

    def setDeleteIsoImage # rubocop:disable Naming/MethodName
      logger.info "Deleting the boot disk ISO image for #{name}"
      compute_resource.iso_delete(bootdisk_isofile, uuid)
    rescue StandardError => e
      detail = ForemanHyperv::Text.sanitize(e.message.to_s.lines.first.to_s)
      failure format(_('Failed to delete ISO image of instance %{name}: %{message}'), name: name, message: detail), e
    end

    # Core's rollback calls the del… twin of a queued set… step; a deleted file stays deleted.
    def delDeleteIsoImage; end # rubocop:disable Naming/MethodName

    private

    def legacy_bootdisk_storage
      compute_attributes&.with_indifferent_access&.dig(:iso_upload_storage)
    end

    def queue_legacy_bootdisk_step(title, priority, step)
      queue.create(name: title % self, priority: priority, action: [self, step])
    end
  end
end
