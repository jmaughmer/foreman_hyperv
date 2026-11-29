# frozen_string_literal: true

module ForemanHyperv
  # The unattended boot disk's lifecycle on this resource. A machine with no
  # operating system is provisioned by attaching a generated ISO, booting from
  # it once, and never booting from it again. Every step is refused rather
  # than guessed when its precondition is not proven: the transfer root the
  # host can read, the DVD drive the host answers by id, the boot order that
  # must come back with the DVD first AND the machine's own disk still in it,
  # the power state a ride needs — a half-attached ISO stays on the host for
  # someone else to find. Included into ForemanHyperv::Hyperv.
  module BootdiskProvisioning
    # foreman_bootdisk's Orchestration::Compute calls exactly these four on
    # the COMPUTE RESOURCE (contract verbatim from the installed release):
    #
    # iso_upload(isofile, uuid, storage_id:) before_build 6
    # iso_attach(File.basename(isofile), uuid, storage_id:) before_build 900
    # iso_detach(uuid) after_build 52
    # iso_delete(isofile, uuid) after_build 53
    #
    # The bytes move by the host's own HTTP pull: iso_upload stages the file
    # on BootdiskTransfer's shelf and the host pulls it, verifying size and
    # sha256 before the final name; the nonce guards the URL, never the path;
    # attach mounts and moves the DVD first in one VM-off step; detach ejects;
    # delete sweeps the basename from every host-reported root.
    BOOTDISK_POWER_REFUSAL =
      N_('The boot disk cannot be attached while the machine is %<state>s: ' \
         'setting a DVD image and moving the boot order both require the ' \
         'machine powered off (measured). Nothing was changed.')

    BOOTDISK_GEN1_REFUSAL = 'The boot disk is refused for a generation %<generation>s machine: this ride ends ' \
                            'in a UEFI boot-order write (fog reads and writes the preferred boot order ' \
                            'through the VMM V2 root, a generation 2 surface), and a BIOS machine boots a ' \
                            'bootdisk ISO through its legacy DVD path with no write needed. Nothing was changed.'

    BOOTDISK_NO_MACHINE_REFUSAL =
      N_('The boot disk ride is refused: no virtual machine %<vm_id>s answers on this ' \
         'resource (the catalog does not hold it and the cluster-owner lookup found ' \
         'nothing). Nothing was transferred or changed.')

    # The generated boot disk boots through a shim, and this lab has never
    # booted that chain under Secure Boot with the default MicrosoftWindows
    # template (the acceptance machine ran Secure Boot OFF). Until one measured
    # Secure Boot boot exists, the flow refuses rather than create a forever-booting machine.
    BOOTDISK_SECURE_BOOT_RIDE_REFUSAL =
      N_('The boot disk is refused for a machine reporting Secure Boot ' \
         'enabled: the generated boot disk boots through a shim this lab has ' \
         'not booted under Secure Boot, so the media would attach to a ' \
         'machine that cannot boot it. Turn Secure Boot off for this machine. ' \
         'Nothing was transferred or changed.')

    BOOTDISK_SECURE_BOOT_CREATE_REFUSAL =
      N_('The boot disk create is refused: this host resolves to UEFI ' \
         'firmware WITH Secure Boot, and the boot disk this create generates ' \
         'boots through a shim this lab has not booted under Secure Boot. ' \
         'Create this host with UEFI firmware (Secure Boot off). ' \
         'Nothing was created.')

    BOOTDISK_NO_ROOTS_WARNING =
      N_('The boot disk file cannot be deleted: the host reported no storage ' \
         'roots, so the sweep had nowhere to look. The file is left in place and ' \
         'the build proceeds.')

    BOOTDISK_TRANSFER_FAILED =
      N_('The boot disk ISO did not reach the host: the host reported receiving ' \
         '%<received>s bytes of the %<requested>s it was asked to fetch. Nothing ' \
         'was attached; the build is aborted rather than left to hang on a missing ' \
         'disc (measured failure mode).')

    # foreman_bootdisk before_build prio 6: put the generated ISO on the
    # host's storage so attach can mount it. The file RIDES, it is not pushed:
    # the WinRM push measured 0.54-0.75 MB/s against the host's own HTTP pull
    # at 148.9 MB/s, so the plugin stages the ISO under a one-shot nonce and
    # fog's fetch_url_to_path has the HOST pull it, verifying status, size and
    # sha256 before the file takes its final name. The move (-Force) replaces
    # whatever that name holds — every check ran on a .part, and a re-build's
    # fresh body must win. Answers the byte count; raises on any failure.
    def iso_upload(isofile, vm_id, options = {})
      storage_id = options.is_a?(Hash) ? options[:storage_id] : nil
      raise ArgumentError, _('iso_upload requires the generated ISO file') if isofile.blank? || !File.file?(isofile)
      raise ArgumentError, _('iso_upload requires a virtual machine id') if vm_id.blank?
      raise ArgumentError, _('iso_upload requires a storage id') if storage_id.blank?

      # Gates before bytes: the ride and storage-root gates are metadata reads
      # (Get-VM, roots) that still precede every byte — a refused ride stages
      # nothing.
      server = bootdisk_ride_check!(vm_id)
      root = bootdisk_storage_root!(storage_id, 'iso_upload', 'transferred', storage_roots)
      # The settings are the ONLY configuration, so the ensure lands the roots
      # at the measured modes. Failures travel BEFORE any byte copies:
      # ConfiguredRootError while dormant, a filesystem error when a root
      # cannot exist, the reachability refusal when the pull URL is closed.
      ForemanHyperv::BootdiskTransfer.ensure_roots!
      # The pull dials the node that printed the machine's row — the cluster
      # shared volume the ISO lands on is only reachable from that side.
      node = reading_node(server)
      node_client = bootdisk_node_client(server)

      nonce = nil
      begin
        staged = ForemanHyperv::BootdiskTransfer.stage(isofile, machine: vm_id)
        nonce = staged.nonce
        # The host-side name is the ISO's basename, never the nonce (attach
        # and delete receive only the basename). A stale file of this name is
        # no refusal — the verified pull moves over it, and the checks ran on
        # the .part, so what lands under this name is exactly this build's ISO.
        target = bootdisk_host_path(root, File.basename(isofile))
        received = node_client.fetch_url_to_path(url: staged.url, path: target,
                                                 sha256: staged.sha256, size: staged.bytes,
                                                 computer_name: node)
        unless received == staged.bytes
          raise ForemanHyperv::OperationRefused,
                format(BOOTDISK_TRANSFER_FAILED, requested: staged.bytes, received: received.inspect)
        end
        staged.bytes
      ensure
        ForemanHyperv::BootdiskTransfer.discard(nonce) if nonce
      end
    end

    # foreman_bootdisk before_build prio 900: mount the transferred ISO and
    # put the DVD first in the boot order. Off required (measured:
    # Set-VMDvdDrive refuses a running machine). fog's drive reads answer nil,
    # one bare Hash, or an Array (measured) — dvd_drive_list normalizes; every
    # call rides the node whose Get-VM printed the row.
    def iso_attach(filename, vm_id, options = {}) # rubocop:disable Naming/PredicateMethod
      storage_id = options.is_a?(Hash) ? options[:storage_id] : nil
      name = bootdisk_filename!(filename, 'iso_attach')
      raise ArgumentError, _('iso_attach requires a virtual machine id') if vm_id.blank?
      raise ArgumentError, _('iso_attach requires a storage id') if storage_id.blank?

      server = bootdisk_ride_check!(vm_id)
      root = bootdisk_storage_root!(storage_id, 'iso_attach', 'attached', storage_roots)
      node = reading_node(server)
      node_client = bootdisk_node_client(server)

      drives = dvd_drive_list(node_client.get_vm_dvd_drive(vm_id: vm_id, computer_name: node))
      drive = drives.first || node_client.add_vm_dvd_drive(vm_id: vm_id, computer_name: node)
      drive_id = drive.is_a?(Hash) ? drive['id'] || drive[:id] : drive
      if drive_id.blank?
        raise ForemanHyperv::OperationRefused,
              _('The boot disk cannot be attached: the host answered no DVD-drive id. Nothing was changed.')
      end
      node_client.set_vm_dvd_drive(id: drive_id, vm_id: vm_id, computer_name: node,
                                   path: bootdisk_host_path(root, name))
      boot = boot_order_with_dvd_first(drive_id, node_client.get_vm_boot_order(vm_id: vm_id, computer_name: node))
      node_client.set_vm_boot_order(vm_id: vm_id, order: boot, computer_name: node)
      true
    end

    # foreman_bootdisk after_build prio 52: eject the media and ALWAYS answer
    # true (measured): the answer runs inside the /unattended/built save and
    # core fails the whole save on a falsy one, wedging the host in build mode.
    # "Nothing to do" is normal; host refusals are logged, never raised.
    # The eject rides the client the machine was READ through: the ENDPOINT
    # client under a node's name hits fog's exact-host refusal, folds into this
    # rescue, and leaves the bootdisk mounted for every later reboot.
    def iso_detach(vm_id) # rubocop:disable Naming/PredicateMethod
      raise ArgumentError, _('iso_detach requires a virtual machine id') if vm_id.blank?

      begin
        server = find_vm_by_uuid(vm_id)
        node = reading_node(server)
        node_client = bootdisk_node_client(server)
        drives = dvd_drive_list(node_client.get_vm_dvd_drive(vm_id: vm_id, computer_name: node))
        loaded = drives.select { |drive| drive.is_a?(Hash) && (drive['path'] || drive[:path]).present? }
        if loaded.empty?
          logger.debug "Hyperv #{name}: bootdisk iso_detach: no drive holds media for #{vm_id}, nothing to eject"
        else
          loaded.each do |drive|
            drive_id = drive['id'] || drive[:id]
            next if drive_id.blank?

            path = drive['path'] || drive[:path]
            begin
              node_client.eject_vm_dvd_drive(id: drive_id, vm_id: vm_id, computer_name: node)
              logger.info "Hyperv #{name}: bootdisk iso_detach ejected #{path} from #{vm_id}"
            rescue StandardError => e
              logger.warn "Hyperv #{name}: bootdisk iso_detach could not eject #{path} from #{vm_id} " \
                          "(#{e.message}); the machine stays as it is and the build proceeds"
            end
          end
        end
      rescue StandardError => e
        logger.warn "Hyperv #{name}: bootdisk iso_detach for #{vm_id} refused (#{e.message}); the build proceeds"
      end
      true
    end

    # foreman_bootdisk after_build prio 53: sweep the basename from the
    # host-reported roots and ALWAYS answer true (a raise would wedge the
    # machine in build mode). Absence is the common answer.
    def iso_delete(isofile, vm_id) # rubocop:disable Naming/PredicateMethod
      # NOT named `name`: a local by that word shadowed ComputeResource#name
      # for the whole method body, so every log line printed the ISO basename
      # where the compute resource name belongs (measured).
      disk_name = bootdisk_filename!(isofile.nil? ? nil : File.basename(isofile.to_s), 'iso_delete')
      raise ArgumentError, _('iso_delete requires a virtual machine id') if vm_id.blank?

      begin
        roots = storage_roots
        if roots.blank?
          logger.warn "Hyperv #{name}: bootdisk iso_delete: #{BOOTDISK_NO_ROOTS_WARNING}"
          return true
        end
        roots.each do |root|
          path = bootdisk_host_path(root, disk_name)
          begin
            removed = client.remove_file(path: path, root: root)
            if removed
              logger.info "Hyperv #{name}: bootdisk iso_delete removed #{path}"
            else
              logger.debug "Hyperv #{name}: bootdisk iso_delete: #{path} was not there"
            end
          rescue StandardError => e
            logger.warn "Hyperv #{name}: bootdisk iso_delete could not sweep #{path} (#{e.message}); " \
                        'the remaining roots are swept anyway'
          end
        end
      rescue StandardError => e
        logger.warn "Hyperv #{name}: bootdisk iso_delete for #{vm_id} failed (#{e.message}); the build proceeds"
      end
      true
    end

    private

    # The ride's machine gates, shared by iso_upload and iso_attach, reading
    # fog's OWN shapes (measured): state, generation, and computer_name — the
    # node whose Get-VM printed the row. Every ride step then dials THROUGH
    # that node's client (bootdisk_node_client), so a clustered machine's
    # writes land on the holding node and no gate asks whether THIS endpoint
    # serves it.
    def bootdisk_ride_check!(vm_id)
      server = find_vm_by_uuid(vm_id)
      raise ForemanHyperv::OperationRefused, format(BOOTDISK_NO_MACHINE_REFUSAL, vm_id: vm_id) unless server

      state = server.state
      raise ForemanHyperv::OperationRefused, format(BOOTDISK_POWER_REFUSAL, state: state.inspect) if state != :Off

      generation = server.generation
      unless generation == :UEFI
        raise ForemanHyperv::OperationRefused, format(BOOTDISK_GEN1_REFUSAL, generation: generation.inspect)
      end

      # Rebuilds ride a machine created before the opt-in and firmware flips
      # outside Foreman, so the ride also refuses off the live model — the same
      # foreman_firmware_type value the edit form shows. Only the bootdisk flow
      # runs this gate.
      if server.foreman_firmware_type == 'uefi_secure_boot'
        raise ForemanHyperv::OperationRefused, BOOTDISK_SECURE_BOOT_RIDE_REFUSAL
      end

      server
    end

    # The client whose WinRM endpoint IS the node holding the machine: fog
    # models carry the client they were READ through, and the endpoint client
    # dialing another node's name meets fog's exact-host refusal (the detach
    # has ridden this since the first pass). A model without a service falls
    # back to the endpoint client, which is honest for a stand-alone host.
    def bootdisk_node_client(server)
      (server.respond_to?(:service) ? server.service : nil) || client
    end

    # The storage_id must be a root the HOST reported — the same fail-closed
    # rule as the provision path's storage_root guard — matched case- and
    # trailing-separator-insensitively, and the host's own spelling is what
    # downstream joins use. The caller reads storage_roots exactly once.
    def bootdisk_storage_root!(storage_id, step, phase, roots)
      asked = storage_id.to_s.strip.chomp('\\')
      match = roots.to_a.find { |root| root.to_s.chomp('\\').casecmp(asked).zero? }
      unless match
        raise ArgumentError, format(
          _('%<step>s: storage_id %<storage_id>s is not a storage root the host reported %<roots>s. ' \
            'Nothing was %<phase>s.'),
          step: step, storage_id: storage_id.inspect, roots: roots.to_a.inspect, phase: phase
        )
      end
      match.to_s.chomp('\\')
    end

    # The host-side path: the root the HOST reported joined to a name validated
    # bare by bootdisk_filename! — the single backslash is the whole join.
    # PathJoin is not reached for: the installed gem loads it only with the
    # request files, and re-guarding validated inputs is honest at four lines.
    def bootdisk_host_path(root, name)
      "#{root.to_s.chomp('\\')}\\#{name}"
    end

    # iso_attach and iso_delete receive a bare filename; refusing here names
    # the step that received a path-shaped one.
    def bootdisk_filename!(value, step)
      name = value.to_s.strip
      raise ArgumentError, format(_('%<step>s requires a filename'), step: step) if name.blank?
      if name.include?('\\') || name.include?('/') || name == '.' || name == '..'
        raise ArgumentError,
              format(_('%<step>s received %<name>s, which is not a bare filename'), step: step, name: name.inspect)
      end

      name
    end

    # fog's drive reads answer nil, ONE bare Hash, or an Array (all three
    # measured); normalizing once here is the honest fix.
    def dvd_drive_list(answer)
      case answer
      when nil then []
      when Array then answer
      else [answer]
      end
    end

    # iso_attach's boot order: DVD first by drive id, then every requestable
    # class the read showed, deduplicated (fog keeps unrequested entries'
    # positions, so a dropped File entry is preserved).
    def boot_order_with_dvd_first(dvd_id, rows)
      classes = Array(rows).filter_map do |entry|
        case entry[:boot_type].to_s
        when 'Network' then 'VMNetworkAdapter'
        when 'Drive' then entry[:device_text].to_s[/\A\s*([A-Za-z]+(?:Drive|Adapter))/, 1]
        end
      end
      [{ 'DvdDrive' => dvd_id }, *classes.uniq.reject { |klass| klass == 'DvdDrive' }]
    end
  end
end
