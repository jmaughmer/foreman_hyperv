# frozen_string_literal: true

module ForemanHyperv
  # The boot disk's eject half: which loaded disc is the plugin's to remove,
  # the eject itself, and the read that proves it. Included into
  # ForemanHyperv::Hyperv beside BootdiskProvisioning, which writes the
  # attach record this concern reads. iso_detach is the entry point and lives
  # there; every method here is its private machinery.
  module BootdiskEject
    private

    # The drive reads answer nil, one bare Hash, or an Array (all measured);
    # normalizing once here is the honest fix.
    def dvd_drive_list(answer)
      case answer
      when nil then []
      when Array then answer
      else [answer]
      end
    end

    def eject_loaded_drives(vm_id)
      server = find_real_vm_by_uuid(vm_id)
      node = reading_node(server)
      node_client = bootdisk_node_client(server)
      drives = dvd_drive_list(node_client.get_vm_dvd_drive(vm_id: vm_id, computer_name: node))
      loaded = drives.select { |drive| extract_dvd_path(drive).present? }
      return logger.debug("Hyperv #{name}: bootdisk iso_detach: no media for #{vm_id}") if loaded.empty?

      recorded = Rails.cache.read(bootdisk_attach_key(vm_id))
      if recorded.present?
        eject, untouched = loaded.partition { |drive| same_windows_path?(extract_dvd_path(drive), recorded) }
      else
        # No record survives (a cache restart, a pre-upgrade build): the
        # shape rule decides, and it needs the reported roots once.
        roots = storage_roots
        eject, untouched = loaded.partition { |drive| boot_disk_shape?(extract_dvd_path(drive), roots) }
      end
      untouched.each do |drive|
        logger.debug "Hyperv #{name}: bootdisk iso_detach: #{extract_dvd_path(drive)} is not the boot disk; it stays"
      end
      return if eject.empty?

      eject.each { |drive| eject_loaded_drive(node_client, node, vm_id, drive) }
    end

    # The eject is the plugin's to perform, and only on its own media: the
    # drive holding the path the attach recorded, or — when no record survives
    # — a drive holding a bootdisk-shaped name under a root the host reported.
    # Every other loaded disc is the operator's and stays.
    def same_windows_path?(left, right)
      normalize_windows_path(left).casecmp(normalize_windows_path(right)).zero?
    end

    # The fallback's shape rule: a bare filename the plugin's own attach would
    # have accepted, under a root the host reported, ending in .iso.
    def boot_disk_shape?(path, roots)
      segments = normalize_windows_path(path).split('\\')
      return false if segments.length < 2

      name = segments.last
      return false unless name.downcase.end_with?('.iso') && bootdisk_shape_name?(name)

      parent = segments[0..-2].join('\\')
      roots.to_a.any? { |root| same_windows_path?(root, parent) }
    end

    # "Passes bootdisk_filename!" stated as a question: the eject selects,
    # it never refuses.
    def bootdisk_shape_name?(name)
      bootdisk_filename!(name, 'iso_detach')
      true
    rescue ArgumentError
      false
    end

    # The eject is proven by the read that follows it: an answer still naming
    # a path says the disc is in the drive and first in boot order, and that
    # is an operator fact, not a warn-and-forget. Like every detach path the
    # answer to the caller stays true — the /unattended/built save fails on a
    # falsy return and wedges the host in build mode.
    def eject_loaded_drive(node_client, node, vm_id, drive)
      drive_id = if drive.is_a?(Hash)
                   drive['id'] || drive[:id]
                 else
                   (drive.respond_to?(:id) ? drive.id : nil)
                 end
      return if drive_id.blank?

      path = extract_dvd_path(drive)
      answer = node_client.eject_vm_dvd_drive(id: drive_id, vm_id: vm_id, computer_name: node)
      left = extract_dvd_path([answer].flatten.compact.first)
      if left.present?
        logger.error "Hyperv #{name}: bootdisk iso_detach asked #{vm_id} to eject #{path}, " \
                     "but the drive still reads #{left}; the disc stays first in boot order until ejected"
      elsif answer.nil?
        logger.warn "Hyperv #{name}: bootdisk iso_detach's eject of #{path} from #{vm_id} answered no re-read; " \
                    'the ejection is unproven and the disc may still be first in boot order'
      else
        logger.info "Hyperv #{name}: bootdisk iso_detach ejected #{path} from #{vm_id}"
      end
    rescue StandardError => e
      logger.error "Hyperv #{name}: bootdisk iso_detach could not eject #{path} from #{vm_id} " \
                   "(#{e.message}); the disc stays first in boot order until ejected"
    end

    # A drive row is a Hash from the raw answer or a fog model on its way
    # through the collection path; the path is the same question either way.
    def extract_dvd_path(row)
      return row['path'] || row[:path] if row.is_a?(Hash)

      row.respond_to?(:path) ? row.path : nil
    end
  end
end
