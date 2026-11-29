# frozen_string_literal: true

module ForemanHyperv
  # The unattended boot disk's lifecycle on this resource: attach a generated
  # ISO, boot from it once, never boot from it again. Every step is refused
  # rather than guessed when its precondition is not proven — the transfer
  # root the host can read, the DVD drive answered by id, the boot order that
  # must come back DVD-first with the machine's own disk still in it, the
  # power state a ride needs. Included into ForemanHyperv::Hyperv.
  module BootdiskProvisioning
    # foreman_bootdisk's Orchestration::Compute calls exactly these four on
    # the COMPUTE RESOURCE (contract verbatim from the installed release):
    # iso_upload(isofile, uuid, storage_id:) before_build 6;
    # iso_attach(File.basename(isofile), uuid, storage_id:) before_build 900;
    # iso_detach(uuid) after_build 52; iso_delete(isofile, uuid) after_build 53.
    # The bytes move by the host's own HTTP pull (stage on the shelf, verify
    # size and sha256 before the final name; the nonce guards the URL, never
    # the path); attach mounts and moves the DVD first in one VM-off step.
    BOOTDISK_POWER_REFUSAL =
      N_('The boot disk cannot be attached while the machine is %<state>s: ' \
         'setting a DVD image and moving the boot order both require the ' \
         'machine powered off (measured). Nothing was changed.')

    BOOTDISK_NO_MACHINE_REFUSAL =
      N_('The boot disk ride is refused: no virtual machine %<vm_id>s answers on this ' \
         'resource (the catalog does not hold it and the cluster-owner lookup found ' \
         'nothing). Nothing was transferred or changed.')

    BOOTDISK_NO_ROOTS_WARNING =
      N_('The boot disk file cannot be deleted: the host reported no storage ' \
         'roots, so the sweep had nowhere to look. The file is left in place and ' \
         'the build proceeds.')

    BOOTDISK_TRANSFER_FAILED =
      N_('The boot disk ISO did not reach the host: the host reported receiving ' \
         '%<received>s bytes of the %<requested>s it was asked to fetch. Nothing ' \
         'was attached; the build is aborted rather than left to hang on a missing ' \
         'disc (measured failure mode).')

    # W3 option B's ride claim: while an async transfer owns a machine, the
    # Rails.cache entry under this key names it. Four hours is the same
    # patience the janitor grants a crashed ride.
    BOOTDISK_TICKET_PREFIX = 'foreman_hyperv/bootdisk_pull/'
    # The deferred power-on rides its own cache entry, written by the power
    # step WHILE the pull runs: a read-modify-write of the ticket itself
    # would race the task's own release and silently lose the request.
    BOOTDISK_POWER_PREFIX = 'foreman_hyperv/bootdisk_power/'
    BOOTDISK_TICKET_TTL = 4.hours

    # foreman_bootdisk before_build prio 6: put the generated ISO on the
    # host's storage so attach can mount it. The file RIDES, it is not pushed
    # (WinRM 0.54-0.75 MB/s against the host's pull at 148.9 MB/s): stage
    # under a one-shot nonce, fog's fetch_url_to_path has the HOST pull and
    # verify status, size and sha256 before the final name, and the move
    # (-Force) replaces whatever the name holds. Answers the byte count.
    def iso_upload(isofile, vm_id, options = {})
      storage_id = options.is_a?(Hash) ? options[:storage_id] : nil
      raise ArgumentError, _('iso_upload requires the generated ISO file') if isofile.blank? || !File.file?(isofile)
      raise ArgumentError, _('iso_upload requires a virtual machine id') if vm_id.blank?

      # Gates before bytes: the metadata reads (Get-VM, roots) precede every byte.
      server = bootdisk_ride_check!(vm_id)
      roots = storage_roots
      root = if storage_id.blank?
               bootdisk_placement_root!(server, 'iso_upload', 'transferred', roots)
             else
               bootdisk_storage_root!(storage_id, 'iso_upload', 'transferred', roots)
             end
      # The settings are the ONLY configuration, so the ensure lands the roots
      # at the measured modes. Failures travel BEFORE any byte copies:
      # ConfiguredRootError while dormant, a filesystem error when a root
      # cannot exist, the reachability refusal when the pull URL is closed.
      ForemanHyperv::BootdiskTransfer.ensure_roots!
      # The pull dials the node that printed the row: the shared volume the
      # ISO lands on is only reachable from that side.
      node = reading_node(server)
      node_client = bootdisk_node_client(server)

      nonce = nil
      handed_off = false
      begin
        staged = ForemanHyperv::BootdiskTransfer.stage(isofile, machine: vm_id)
        nonce = staged.nonce
        # The host-side name is the ISO's basename, never the nonce (attach
        # and delete receive only the basename). A stale file of this name is
        # no refusal — the verified pull moves over it, and the checks ran on
        # the .part, so what lands under this name is exactly this build's ISO.
        target = bootdisk_host_path(root, File.basename(isofile))
        handed_off = bootdisk_ticket_async?(vm_id, staged, target: target, root: root, node: node)
        return staged.bytes if handed_off

        received = node_client.fetch_url_to_path(url: staged.url, path: target,
                                                 sha256: staged.sha256, size: staged.bytes,
                                                 computer_name: node)
        unless received == staged.bytes
          raise ForemanHyperv::OperationRefused,
                format(BOOTDISK_TRANSFER_FAILED, requested: staged.bytes, received: received.inspect)
        end
        staged.bytes
      ensure
        ForemanHyperv::BootdiskTransfer.discard(nonce) if nonce && !handed_off
      end
    end

    # The BootdiskPull task's whole side of an async ride: pull the staged
    # file to the target, release the ride claim, run the normal attach under
    # it, and power on ONLY if a power step deferred itself to the ride. The
    # pull consumes the staged bytes on BOTH outcomes — the shelf copy is
    # discarded whether the host answered the full count or died mid-flight —
    # and a failed pull ALSO releases the claim (a stranded claim would stand
    # every later attach/power/detach/delete down for the ticket's whole
    # TTL), then raises into the task; the operator retries the build.
    def bootdisk_finish_pull(ticket_key) # rubocop:disable Naming/PredicateMethod
      raw = Rails.cache.read(ticket_key)
      return true if raw.blank? # a retried task after a finished ride: nothing left to do

      ticket = raw.with_indifferent_access
      vm_id = ticket[:vm_id]
      server = find_vm_by_uuid(vm_id)
      if server.nil?
        ForemanHyperv::BootdiskTransfer.discard(ticket[:nonce])
        Rails.cache.delete(ticket_key)
        Rails.cache.delete(bootdisk_power_key(vm_id))
        raise ForemanHyperv::OperationRefused, format(BOOTDISK_NO_MACHINE_REFUSAL, vm_id: vm_id)
      end
      node_client = bootdisk_node_client(server)
      begin
        received = node_client.fetch_url_to_path(url: ticket[:url], path: ticket[:target],
                                                 sha256: ticket[:sha256], size: ticket[:bytes],
                                                 computer_name: ticket[:node])
        unless received == ticket[:bytes].to_i
          raise ForemanHyperv::OperationRefused,
                format(BOOTDISK_TRANSFER_FAILED, requested: ticket[:bytes], received: received.inspect)
        end
      rescue StandardError
        # The claim is not single-use like the bytes: leave it behind and the
        # ride stands every later attach/power/detach/delete down until the
        # TTL expires.
        Rails.cache.delete(ticket_key)
        Rails.cache.delete(bootdisk_power_key(vm_id))
        raise
      ensure
        # The staged bytes are single-use: this pull consumed them whether it
        # answered the full count or died mid-flight, so the shelf copy is
        # discarded on BOTH paths — a success that leaves the ISO on the
        # shelf is a leak the janitor must later chase for nothing.
        ForemanHyperv::BootdiskTransfer.discard(ticket[:nonce])
      end
      # The claim is released BEFORE the attach: iso_attach answers true
      # without mounting while a claim is live, so the attach must ride an
      # already-released ride.
      Rails.cache.delete(ticket_key)
      # split, not File.basename: the target is a Windows path and Foreman
      # runs on Linux, where basename never sees the backslash.
      disk_name = bootdisk_filename!(ticket[:target].to_s.split('\\').last.to_s, 'iso_attach')
      raise ArgumentError, _('iso_attach requires a virtual machine id') if vm_id.blank?
      server = attach_bootdisk_iso(disk_name, vm_id, storage_id: ticket[:root])
      # Read the power key AFTER the pull: a power step that landed while
      # the bytes moved wrote the key rather than the already-stale ticket
      # copy this task read at entry. The ticket check keeps any ride that
      # still carries the mark on its ticket.
      power_requested = Rails.cache.read(bootdisk_power_key(vm_id)) || ticket[:power]
      Rails.cache.delete(bootdisk_power_key(vm_id))
      # The attach already read this machine through the holding node: a
      # second read here would ask the endpoint for a VM it may not see.
      server&.start if power_requested
      true
    end

    # Core's power steps (creations setComputePowerUp at prio 1000, rebuilds
    # the seams 901) land while an async pull still owns the ride: booting
    # now would boot with no media mounted, so the step marks the ride and
    # the task powers the machine once the ISO is attached. The mark is its
    # own key, not a ticket rewrite: the task may release the ticket between
    # reading it here and writing it back, and a mark written onto a
    # released ticket is a machine left off forever.
    def start_vm(uuid)
      return super if Rails.cache.read(bootdisk_ticket_key(uuid)).blank?

      Rails.cache.write(bootdisk_power_key(uuid), true, expires_in: BOOTDISK_TICKET_TTL)
      if Rails.cache.read(bootdisk_ticket_key(uuid)).blank?
        # The task released the claim right before this write: whoever
        # released it never saw the mark, so this step powers on itself
        # rather than leave the machine off.
        Rails.cache.delete(bootdisk_power_key(uuid))
        return super
      end

      logger.info "Hyperv #{name}: the boot disk transfer owns #{uuid}; it answers for the power-on"
      true
    end

    # foreman_bootdisk before_build prio 900: fog's attach compound mounts the
    # transferred ISO and moves the DVD first in ONE shell. Off required
    # (measured); the call rides the holding node.
    def iso_attach(filename, vm_id, options = {}) # rubocop:disable Naming/PredicateMethod
      storage_id = options.is_a?(Hash) ? options[:storage_id] : nil
      # NOT named `name`: a local by that word shadows ComputeResource#name
      # for the whole method body, so the log line below would print the ISO
      # filename where the compute resource name belongs.
      disk_name = bootdisk_filename!(filename, 'iso_attach')
      raise ArgumentError, _('iso_attach requires a virtual machine id') if vm_id.blank?
      if bootdisk_ticket(vm_id).present?
        logger.info "Hyperv #{name}: an async boot disk transfer owns #{vm_id}; it attaches under itself"
        return true
      end

      attach_bootdisk_iso(disk_name, vm_id, storage_id: storage_id)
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
      if bootdisk_ticket(vm_id).present?
        logger.info "Hyperv #{name}: an async boot disk transfer owns #{vm_id}; the eject waits for it"
        return true
      end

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
      # A blank isofile is nothing to sweep: after_build has no file to name
      # for a non-bootdisk build, and an ArgumentError here would fail the
      # built save and wedge the host in build mode — so answer true.
      if isofile.blank?
        logger.info "Hyperv #{name}: bootdisk iso_delete received no file for #{vm_id}; nothing to sweep"
        return true
      end
      disk_name = bootdisk_filename!(File.basename(isofile.to_s), 'iso_delete')
      raise ArgumentError, _('iso_delete requires a virtual machine id') if vm_id.blank?
      if bootdisk_ticket(vm_id).present?
        logger.info "Hyperv #{name}: an async boot disk transfer owns #{vm_id}; the sweep waits for it"
        return true
      end

      begin
        roots = storage_roots
        if roots.blank?
          logger.warn "Hyperv #{name}: bootdisk iso_delete: #{BOOTDISK_NO_ROOTS_WARNING}"
          return true
        end
        # One wire call for the whole sweep: the roots ride in a single batch,
        # and each answer is reported against the target it belongs to.
        targets = roots.map { |root| { path: bootdisk_host_path(root, disk_name), root: root } }
        Array(client.remove_files(targets: targets)).each_with_index do |result, index|
          path = targets[index][:path]
          answer = result.is_a?(Hash) ? result.with_indifferent_access : {}
          removed = result.is_a?(Hash) ? answer[:removed] : result
          if answer[:error].present?
            logger.warn "Hyperv #{name}: bootdisk iso_delete could not sweep #{path} (#{answer[:error]}); " \
                        'the remaining roots are swept anyway'
          elsif removed
            logger.info "Hyperv #{name}: bootdisk iso_delete removed #{path}"
          else
            logger.debug "Hyperv #{name}: bootdisk iso_delete: #{path} was not there"
          end
        end
      rescue StandardError => e
        logger.warn "Hyperv #{name}: bootdisk iso_delete for #{vm_id} failed (#{e.message}); the build proceeds"
      end
      true
    end

    # The host forms boot-disk storage selector needs the roots: the bootdisk
    # face of the destroy concerns host-reported list.
    def bootdisk_storage_roots
      storage_roots
    end

    private

    # The attach's machine-facing half, shared by iso_attach and the pull
    # task: read and gate the machine, resolve the root the HOST reported,
    # then mount the ISO and move the DVD first through the holding node's
    # client. Answers the read server so a caller that needs the machine
    # afterwards (the task's deferred power-on) never re-reads it.
    def attach_bootdisk_iso(disk_name, vm_id, storage_id:)
      server = bootdisk_ride_check!(vm_id)
      roots = storage_roots
      root = if storage_id.blank?
               bootdisk_placement_root!(server, 'iso_attach', 'attached', roots)
             else
               bootdisk_storage_root!(storage_id, 'iso_attach', 'attached', roots)
             end
      node = reading_node(server)
      node_client = bootdisk_node_client(server)

      node_client.attach_vm_boot_dvd(vm_id: vm_id, path: bootdisk_host_path(root, disk_name),
                                     secure_boot_template: bootdisk_secure_boot_template(server),
                                     computer_name: node)
      server
    end

    # The ride's machine gate, shared by iso_upload and iso_attach: fog's
    # OWN state read decides power (measured: Set-VMDvdDrive refuses a
    # running machine). Generation and Secure Boot are no gates, and the
    # row's computer_name names the node every step dials through.
    def bootdisk_ride_check!(vm_id)
      server = find_vm_by_uuid(vm_id)
      raise ForemanHyperv::OperationRefused, format(BOOTDISK_NO_MACHINE_REFUSAL, vm_id: vm_id) unless server

      state = server.state
      raise ForemanHyperv::OperationRefused, format(BOOTDISK_POWER_REFUSAL, state: state.inspect) if state != :Off

      server
    end

    # The client whose WinRM endpoint IS the node holding the machine: fog
    # models carry the client they were READ through, and the endpoint client
    # dialing another node meets fog's exact-host refusal.
    def bootdisk_node_client(server)
      (server.respond_to?(:service) ? server.service : nil) || client
    end

    # The generated media boots through a shim the default Microsoft Windows
    # template rejects, so a machine reporting Secure Boot gets the
    # certificate-authority template switched in the same compound write.
    def bootdisk_secure_boot_template(server)
      server.foreman_firmware_type == 'uefi_secure_boot' ? 'MicrosoftUEFICertificateAuthority' : nil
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

    # foreman_bootdisk hands storage_id down from compute_attributes, which
    # the UI and API may leave blank (review P1.2). Blank then rides the
    # machine's OWN placement: the longest host-reported root its config path
    # sits under, separator-bounded so Volume1 never answers for Volume10.
    # When no root is derivable the refusal names every fact it looked at.
    def bootdisk_placement_root!(server, step, phase, roots)
      path = server.path.to_s
      under = roots.to_a
                   .map { |root| root.to_s.chomp('\\') }
                   .select { |root| !root.empty? && path.downcase.start_with?("#{root.downcase}\\") }
                   .max_by(&:length)
      return under if under

      default = hypervisor_vm_path
      match = roots.to_a.find { |root| !default.empty? && root.to_s.chomp('\\').casecmp(default.chomp('\\')).zero? }
      return match.to_s.chomp('\\') if match

      raise ArgumentError, format(
        _('%<step>s: no storage id was given, the machine path %<path>s sits under no reported root, ' \
          'and the endpoint default %<default>s is not one of %<roots>s. Nothing was %<phase>s.'),
        step: step, path: path.inspect, default: default.inspect, roots: roots.to_a.inspect, phase: phase
      )
    end

    # The endpoints default VM directory; an endpoint that will not answer
    # it simply has none, which the refusal above then names.
    def hypervisor_vm_path
      hypervisor.virtual_machine_path.to_s
    rescue StandardError
      ''
    end

    # W3 option B: past the configured megabyte threshold the multi-minute
    # WAN pull moves to a foreman-tasks task, and the cache entry is the ride
    # claim the build queue stands down under (attach, power, detach and
    # delete all check it). The task re-reads the ticket, so everything the
    # pull needs travels in it. A dispatch failure answers false and the
    # sync pull proceeds: the async path is an optimization, never a new
    # single point of failure.
    def bootdisk_ticket_async?(vm_id, staged, target:, root:, node:)
      limit = Setting[:hyperv_bootdisk_async_pull_mb].to_i
      return false if limit <= 0 || staged.bytes <= limit.megabytes

      key = bootdisk_ticket_key(vm_id)
      # A new ride claims a clean slate: a power mark left by an earlier
      # ride would boot THIS build's machine before its own power step asks.
      Rails.cache.delete(bootdisk_power_key(vm_id))
      Rails.cache.write(key, { vm_id: vm_id, url: staged.url, nonce: staged.nonce,
                               sha256: staged.sha256, bytes: staged.bytes,
                               target: target, root: root, node: node },
                        expires_in: BOOTDISK_TICKET_TTL)
      begin
        ForemanTasks.async_task(ForemanHyperv::BootdiskPull, id, key)
        true
      rescue StandardError => e
        Rails.cache.delete(key)
        logger.warn "Hyperv #{name}: the boot disk transfer task could not start (#{e.message}); " \
                    'the pull runs inline instead'
        false
      end
    end

    def bootdisk_ticket_key(vm_id)
      "#{BOOTDISK_TICKET_PREFIX}#{vm_id}"
    end

    def bootdisk_power_key(vm_id)
      "#{BOOTDISK_POWER_PREFIX}#{vm_id}"
    end

    def bootdisk_ticket(vm_id)
      Rails.cache.read(bootdisk_ticket_key(vm_id))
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
  end
end
