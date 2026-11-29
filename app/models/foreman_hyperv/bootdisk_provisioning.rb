# frozen_string_literal: true

module ForemanHyperv
  # The unattended boot disk's lifecycle on this resource.
  #
  # A machine with no operating system is provisioned by attaching a generated
  # ISO, booting from it once, and never booting from it again. Every step is its
  # own round trip against a host that may be seconds away, and every step is
  # refused rather than guessed when its precondition is not proven: the transfer
  # root the host can actually read, the DVD drive the host answers by id, the
  # boot order that must come back with the DVD first AND the machine's own disk
  # still in it, the power state a ride needs. A machine that is not there, a
  # generation this ride does not serve, or a secure-boot shape the ride cannot
  # survive is refused before anything is staged, because a half-attached ISO
  # stays on the host for someone else to find.
  #
  # Included into ForemanHyperv::Hyperv: the iso_* steps are the public surface
  # the controller and the pull service drive; the checks and path helpers beside
  # them stay private on the model.
  module BootdiskProvisioning

    # -- bootdisk PR-2: the iso_* quartet --------------------------------------
    #
    # foreman_bootdisk's Orchestration::Compute calls exactly these four on the
    # COMPUTE RESOURCE (contract verbatim from the installed 24.1.0):
    #
    # iso_upload(isofile, uuid, storage_id:) before_build 6
    # iso_attach(File.basename(isofile), uuid, storage_id:) before_build 900
    # iso_detach(uuid) after_build 52
    # iso_delete(isofile, uuid) after_build 53
    #
    # The bytes move by the host's own HTTP pull (Decision 2): iso_upload puts
    # the file on BootdiskTransfer's shelf and hands the host fog's
    # fetch_url_to_path, which refuses anything whose size or host-side sha256
    # disagrees BEFORE the file takes its final name. The host-side file is
    # named for the ISO's basename — attach and delete receive that basename
    # and no nonce, so the nonce guards the URL, never the path. Attach sets
    # the drive's media and moves the DVD to the front of the UEFI boot order
    # in one VM-off step (both Add/Set-VMDvdDrive and Set-VMFirmware fail on a
    # running machine — measured, spike 0.4); detach ejects; delete sweeps the
    # basename out of every root the host itself reported, fog's scoped
    # remove_file answering absence as false so a repeated cleanup is an
    # answer, not a failure.
    #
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

    BOOTDISK_NODE_REFUSAL =
      N_('The boot disk ride is refused: the machine lives on cluster node %<node>s, which ' \
         'this endpoint cannot write (the cluster role names no owner, or an owner whose ' \
         'endpoint is not this one). The cluster shared volume the ISO lands on is only ' \
         'reachable from the owning side. Nothing was transferred or changed.')

    # bootdisk PR-5, Decision 5: the generated boot disk boots through a
    # shim, and this lab has never booted that chain under Secure Boot with
    # the default MicrosoftWindows template — the acceptance machine ran with
    # Secure Boot OFF, which is why nothing failed there. Until one measured
    # Secure Boot boot exists (and the bootdisk EFI-binary provenance is
    # known), the flow refuses rather than create a forever-booting machine.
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

    # foreman_bootdisk before_build prio 6 (Orchestration::Compute#setBuild):
    # move the generated bootdisk ISO onto the Hyper-V host's storage so the
    # attach step can mount it. The file RIDES, it is not pushed: Decision 2
    # measured the WinRM push at 0.54-0.75 MB/s against the host's own HTTP
    # pull at 148.9 MB/s, so the plugin stages the ISO under a one-shot nonce
    # and fog's fetch_url_to_path has the HOST pull it — verifying status,
    # byte count and sha256 on the host BEFORE the file takes its final name.
    # The final move (-Force) replaces whatever that name holds, which is
    # exactly what a rebuild needs: foreman_bootdisk names the ISO after the
    # host (24.1.0 bootdisk_isofile is "#{name}.iso"), so a host's second
    # build re-pulls under the same name and the freshly verified body must
    # win — and it can: every check runs on a temporary.part, so nothing
    # that failed status, size or sha256 ever reaches the final name. The
    # staged copy is deleted in the ensure either way: a leaked served ISO
    # holds disk and host keys.
    # Answers the transferred byte count; raises on any failure, because a
    # build that proceeds without its media installs from the network instead.
    def iso_upload(isofile, vm_id, options = {})
      storage_id = options.is_a?(Hash) ? options[:storage_id] : nil
      raise ArgumentError, _('iso_upload requires the generated ISO file') if isofile.blank? || !File.file?(isofile)
      raise ArgumentError, _('iso_upload requires a virtual machine id') if vm_id.blank?
      raise ArgumentError, _('iso_upload requires a storage id') if storage_id.blank?

    # Gates before bytes: the fog-capability and pull-mode gates precede
    # EVERY read (measured); the ride gate and the storage-root gate that
    # follow them are metadata reads (Get-VM, Get-VMFirmware, the roots
    # resolution) that still precede every byte — a refused ride stages
    # nothing. (Measured: the earlier "every gate before any WinRM"
    # wording overstated the measured order, and the ensure_roots note
    # below keeps the honest version.)
      bootdisk_ride_check!(vm_id)
      root = bootdisk_storage_root!(storage_id, 'iso_upload', 'transferred', storage_roots)
    # The shelf must exist before anything stages onto it. The settings are
    # the ONLY configuration (nothing creates these dirs at install), so a
    # configured-but-never-used deploy has no roots yet; the ensure lands
    # them at the measured modes. Its failures ride through here BEFORE any
    # byte copies — behind only the ride gate's two metadata reads
    # (measured), never behind a transfer: ConfiguredRootError while
    # the settings are blank (the dormant state — and a truly dormant
    # install never reaches this line at all, having no bootdisk host to
    # ride), a filesystem error when a root cannot exist (a broken
    # deployment, not a dormant one), and the snippet refusal the moment
    # the pull URL would be a lie.
      ForemanHyperv::BootdiskTransfer.ensure_roots!

      nonce = nil
      begin
        staged = ForemanHyperv::BootdiskTransfer.stage(isofile, machine: vm_id)
        nonce = staged.nonce
    # The host-side name is the ISO's basename, never the nonce: iso_attach
    # and iso_delete receive only the basename (core hands them
    # File.basename(isofile)). A stale file of this name is no refusal —
    # the verified pull moves over it (-Force), and because the checks ran
    # on the.part, the bytes under this name after the move are exactly
    # this build's ISO, the one iso_attach then mounts.
        target = bootdisk_host_path(root, File.basename(isofile))
        received = client.fetch_url_to_path(url: staged.url, path: target,
                                            sha256: staged.sha256, size: staged.bytes)
        unless received == staged.bytes
          raise ForemanHyperv::OperationRefused,
                format(BOOTDISK_TRANSFER_FAILED, requested: staged.bytes, received: received.inspect)
        end
        staged.bytes
      ensure
        ForemanHyperv::BootdiskTransfer.discard(nonce) if nonce
      end
    end

    # foreman_bootdisk before_build prio 900 (Orchestration::Compute#setBuild):
    # mount the transferred ISO and put the DVD first in the boot order. The
    # machine must be Off (measured: Set-VMDvdDrive refuses a running machine)
    # and generation 2 (this ride ends in the UEFI boot-order write). fog's
    # drive reads answer nil, ONE bare Hash, or an Array (measured) —
    # dvd_drive_list normalizes all three. Fog's write requests take the
    # computer_name of the node whose Get-VM printed the row (fog's own
    # Servers#get answers it, including through the cluster-owner fallback);
    # every drive call and both boot-order calls ride it, which is also what
    # keeps a clustered machine's writes on the node that holds it.
    def iso_attach(filename, vm_id, options = {})
      storage_id = options.is_a?(Hash) ? options[:storage_id] : nil
      name = bootdisk_filename!(filename, 'iso_attach')
      raise ArgumentError, _('iso_attach requires a virtual machine id') if vm_id.blank?
      raise ArgumentError, _('iso_attach requires a storage id') if storage_id.blank?

      server = bootdisk_ride_check!(vm_id)
      root = bootdisk_storage_root!(storage_id, 'iso_attach', 'attached', storage_roots)
      node = reading_node(server)

      drives = dvd_drive_list(client.get_vm_dvd_drive(vm_id: vm_id, computer_name: node))
      drive = drives.first || client.add_vm_dvd_drive(vm_id: vm_id, computer_name: node)
      drive_id = drive.is_a?(Hash) ? drive['id'] || drive[:id] : drive
      if drive_id.blank?
        raise ForemanHyperv::OperationRefused,
              _('The boot disk cannot be attached: the host answered no DVD-drive id. Nothing was changed.')
      end
      client.set_vm_dvd_drive(id: drive_id, vm_id: vm_id, computer_name: node,
                              path: bootdisk_host_path(root, name))
      boot = boot_order_with_dvd_first(drive_id, client.get_vm_boot_order(vm_id: vm_id, computer_name: node))
      client.set_vm_boot_order(vm_id: vm_id, order: boot, computer_name: node)
      true
    end

    # foreman_bootdisk after_build prio 52 (Orchestration::Compute#built):
    # eject the media, and ALWAYS answer true (measured, finding 3). The
    # answer runs inside the /unattended/built save, and core fails the whole
    # save on a falsy step answer (evidence/core-orchestration.rb:149) — which
    # would leave the host in build mode with a live token forever. "Nothing
    # to do" is this step's normal answer; a host refusal too is logged, never
    # raised. The signature carries no filename (prio 52 is uuid-only), so
    # every drive still REPORTING media is ejected — by contract, not accident.
    # The machine read is best-effort: whatever node fog's fallback can reach
    # gets the eject — and (measured) sends the eject THROUGH that
    # node's own client. A machine that moved off the endpoint mid-build is
    # read through vm_from_cluster_owner, which dials the owner node; sending
    # the DVD read and eject through the ENDPOINT client with that node's
    # computer_name is the trap create_vm's comment names: fog's
    # exact-host gate refuses another node before the cmdlet runs, the refusal
    # folds into this method's answer-true rescue, and the bootdisk stays
    # mounted — every later reboot boots it again. server.service is the
    # client the machine was read through (for a machine the endpoint still
    # sees, that is simply the endpoint's own client, so the common path does
    # not change shape). The one residue is fog's own name registration: a
    # split-DNS node reporting a ComputerName that matches neither address
    # behind it still refuses on the owner client too — base behavior, never
    # worse, and name discovery is fog's business.
    def iso_detach(vm_id)
      raise ArgumentError, _('iso_detach requires a virtual machine id') if vm_id.blank?

      begin
        server = find_vm_by_uuid(vm_id)
        node = reading_node(server)
        node_client = server.respond_to?(:service) ? server.service : nil
        node_client ||= client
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

    # foreman_bootdisk after_build prio 53 (Orchestration::Compute#built):
    # delete the transferred ISO, and ALWAYS answer true — same built-save
    # arithmetic as detach, and worse here: delete runs AFTER detach already
    # ejected, so the path cannot be read from the drive any more and the step
    # sweeps the host-reported roots for the basename instead. A raise would
    # make every later built retry fail at detach with nothing left to eject,
    # wedging the machine in build mode forever. Absence is the common answer
    # (every non-bootdisk build sweeps nothing), so each root answers quietly
    # and only a real host error is logged.
    def iso_delete(isofile, vm_id)
    # NOT named `name`: a local by that word shadowed ComputeResource#name
    # for the whole method body (Ruby binds the bare `name` in the log lines
    # below to the local, not the method), so every line printed the ISO
    # basename where the compute resource name belongs (measured).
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
    # fog's OWN shapes (measured, finding 4): server.state is the hypervenum
    # (:Off/:Running/...), server.generation is:BIOS/:UEFI, and
    # computer_name is the node whose Get-VM printed the row. The
    # endpoint-node rule is the fail-closed one every other cluster write
    # rides: on a clustered CR the ISO lands on the cluster shared volume, so
    # the ride may only run when the node that owns the machine is the node
    # this endpoint is. A stand-alone host answers no cluster and passes.
    def bootdisk_ride_check!(vm_id)
      server = find_vm_by_uuid(vm_id)
      raise ForemanHyperv::OperationRefused, format(BOOTDISK_NO_MACHINE_REFUSAL, vm_id: vm_id) unless server

      state = server.state
      raise ForemanHyperv::OperationRefused, format(BOOTDISK_POWER_REFUSAL, state: state.inspect) if state != :Off

      generation = server.generation
      unless generation == :UEFI
        raise ForemanHyperv::OperationRefused, format(BOOTDISK_GEN1_REFUSAL, generation: generation.inspect)
      end

    # bootdisk PR-5, Decision 5's LIVE seam: rebuilds ride a machine that
    # was created before the opt-in (its stored attrs carry no
    # provision_method for the create seam to see) and firmware can be
    # flipped outside Foreman, so the ride also refuses off the live model.
    # The read is FogExtensions::Hyperv::Server#foreman_firmware_type —
    # the same value the edit form shows — and this gate runs inside the
    # bootdisk flow only, so no ordinary host can meet it.
      if server.foreman_firmware_type == 'uefi_secure_boot'
        raise ForemanHyperv::OperationRefused, BOOTDISK_SECURE_BOOT_RIDE_REFUSAL
      end

      node = reading_node(server)
      if endpoint_cluster && node.present? && !endpoint_serves_node?(node)
        raise ForemanHyperv::OperationRefused, format(BOOTDISK_NODE_REFUSAL, node: node)
      end

      server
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

    # The host-side path for a bootdisk file: the root the HOST reported
    # joined to a name validated bare by bootdisk_filename! (no separators,
    # no traversal), so the single backslash here is the whole join. The
    # plugin does not reach for Fog::Hyperv::PathJoin — the installed gem
    # loads it only with the request files, and re-implementing a guard whose
    # inputs are already validated is honest at four lines.
    def bootdisk_host_path(root, name)
      "#{root.to_s.chomp('\\')}\\#{name}"
    end

    # iso_attach and iso_delete receive a bare filename (core hands
    # iso_attach File.basename(isofile)). A path-shaped or traversing name
    # would die in PathJoin's separator guard anyway; refusing here names the
    # step that received it.
    def bootdisk_filename!(value, step)
      name = value.to_s.strip
      raise ArgumentError, format(_('%<step>s requires a filename'), step: step) if name.blank?
      if name.include?('\\') || name.include?('/') || name == '.' || name == '..'
        raise ArgumentError,
              format(_('%<step>s received %<name>s, which is not a bare filename'), step: step, name: name.inspect)
      end

      name
    end

    # fog's drive reads answer in three shapes — nil when the VM has no DVD drive, ONE
    # bare Hash when it has one, an Array of Hashes when it has several (all three measured
    # on the lab host 2026-11-24). Array turns the Hash into [key, value] pairs and
    # Hash#first is one pair, so both would lie; normalizing once here is the honest fix.
    def dvd_drive_list(answer)
      case answer
      when nil then []
      when Array then answer
      else [answer]
      end
    end

    # iso_attach's boot-order composition: the DVD first, named by drive id
    # (the one class fog's request contract lets a caller name), then every
    # requestable class the read showed in read order, deduplicated, DvdDrive
    # removed — a File boot entry has no requestable class (its Device is
    # null, measured) and fog's write script keeps unrequested
    # entries' positions, so dropping it here preserves it rather than
    # deleting it.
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
