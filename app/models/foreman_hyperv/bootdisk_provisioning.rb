# frozen_string_literal: true

module ForemanHyperv
  # The unattended boot disk's lifecycle: attach a generated ISO, boot from it
  # once, never again. Every step is refused rather than guessed when its
  # precondition is not proven. Included into ForemanHyperv::Hyperv.
  module BootdiskProvisioning
    # foreman_bootdisk calls iso_upload/iso_attach (before_build) then
    # iso_detach/iso_delete (after_build) on the compute resource. The bytes
    # move by the host's own HTTP pull (WinRM push is far slower than the
    # host's pull); attach mounts and moves the DVD first in one VM-off step.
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

    # Async ride: while an async transfer owns a machine, the cache entry under
    # this key names it; the power step writes its own deferred-on key rather
    # than rewriting the ticket (a read-modify-write would race the release).
    BOOTDISK_TICKET_PREFIX = 'foreman_hyperv/bootdisk_pull/'
    BOOTDISK_POWER_PREFIX = 'foreman_hyperv/bootdisk_power/'
    BOOTDISK_TICKET_TTL = 4.hours

    # Put the generated ISO on the host's storage. The file rides, it is not
    # pushed: stage under a one-shot nonce, the host pulls and verifies status,
    # size and sha256 before the final name. Answers the byte count.
    def iso_upload(isofile, vm_id, options = {})
      storage_id = options.is_a?(Hash) ? options[:storage_id] : nil
      raise ArgumentError, _('iso_upload requires the generated ISO file') if isofile.blank? || !File.file?(isofile)
      raise ArgumentError, _('iso_upload requires a virtual machine id') if vm_id.blank?

      server = bootdisk_ride_check!(vm_id)
      roots = storage_roots
      root = if storage_id.blank?
               bootdisk_placement_root!(server, 'iso_upload', 'transferred', roots)
             else
               bootdisk_storage_root!(storage_id, 'iso_upload', 'transferred', roots)
             end
      ForemanHyperv::BootdiskTransfer.ensure_roots!
      node = reading_node(server)
      node_client = bootdisk_node_client(server)

      nonce = nil
      handed_off = false
      begin
        staged = ForemanHyperv::BootdiskTransfer.stage(isofile, machine: vm_id)
        nonce = staged.nonce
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

    # The async task's side: pull the staged file, release the ride claim, run
    # the normal attach, then power on only if a power step deferred itself.
    # The staged bytes are consumed on both outcomes; a failed pull also
    # releases the claim (a stranded claim stands every later step down for
    # the whole TTL), then raises so the operator retries the build.
    def bootdisk_finish_pull(ticket_key) # rubocop:disable Naming/PredicateMethod
      raw = Rails.cache.read(ticket_key)
      return true if raw.blank? # a retried task after a finished ride: nothing left to do

      ticket = raw.with_indifferent_access
      vm_id = ticket[:vm_id]
      # The claim is live right now: the real read, never the stand-in —
      # this step mounts media on the actual machine.
      server = find_real_vm_by_uuid(vm_id)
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
        Rails.cache.delete(ticket_key)
        Rails.cache.delete(bootdisk_power_key(vm_id))
        raise
      ensure
        ForemanHyperv::BootdiskTransfer.discard(ticket[:nonce])
      end
      Rails.cache.delete(ticket_key)
      disk_name = bootdisk_filename!(ticket[:target].to_s.split('\\').last.to_s, 'iso_attach')
      raise ArgumentError, _('iso_attach requires a virtual machine id') if vm_id.blank?
      server = attach_bootdisk_iso(disk_name, vm_id, storage_id: ticket[:root])
      power_requested = Rails.cache.read(bootdisk_power_key(vm_id)) || ticket[:power]
      Rails.cache.delete(bootdisk_power_key(vm_id))
      server&.start if power_requested
      true
    end

    # Power steps landing during an async pull would boot with no media
    # mounted, so the step marks the ride and the task powers on once the ISO
    # is attached. The mark is its own key: a mark written onto a released
    # ticket is a machine left off forever.
    def start_vm(uuid)
      return super if Rails.cache.read(bootdisk_ticket_key(uuid)).blank?

      Rails.cache.write(bootdisk_power_key(uuid), true, expires_in: BOOTDISK_TICKET_TTL)
      if Rails.cache.read(bootdisk_ticket_key(uuid)).blank?
        Rails.cache.delete(bootdisk_power_key(uuid))
        return super
      end

      logger.info "Hyperv #{name}: the boot disk transfer owns #{uuid}; it answers for the power-on"
      true
    end

    # Mount the transferred ISO and move the DVD first in one shell. Off
    # required (measured); the call rides the holding node.
    def iso_attach(filename, vm_id, options = {}) # rubocop:disable Naming/PredicateMethod
      storage_id = options.is_a?(Hash) ? options[:storage_id] : nil
      # NOT named `name`: a local by that word shadows ComputeResource#name
      # for the whole method body, corrupting the log line below.
      disk_name = bootdisk_filename!(filename, 'iso_attach')
      raise ArgumentError, _('iso_attach requires a virtual machine id') if vm_id.blank?
      if bootdisk_ticket(vm_id).present?
        logger.info "Hyperv #{name}: an async boot disk transfer owns #{vm_id}; it attaches under itself"
        return true
      end

      attach_bootdisk_iso(disk_name, vm_id, storage_id: storage_id)
      true
    end

    # Eject the media and ALWAYS answer true: the answer runs inside the
    # /unattended/built save and core fails the whole save on a falsy one.
    # "Nothing to do" is normal; host refusals are logged, never raised. Rides
    # the client the machine was read through.
    def iso_detach(vm_id) # rubocop:disable Naming/PredicateMethod
      raise ArgumentError, _('iso_detach requires a virtual machine id') if vm_id.blank?
      if bootdisk_ticket(vm_id).present?
        logger.info "Hyperv #{name}: an async boot disk transfer owns #{vm_id}; the eject waits for it"
        return true
      end

      begin
        server = find_real_vm_by_uuid(vm_id)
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

    # Sweep the basename from the host-reported roots and ALWAYS answer true
    # (a raise wedges the machine in build mode). Absence is the common answer.
    def iso_delete(isofile, vm_id) # rubocop:disable Naming/PredicateMethod
      # NOT named `name`: a local by that word shadowed ComputeResource#name
      # for the whole method body (measured).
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

    # The bootdisk face of the destroy concerns host-reported storage roots.
    def bootdisk_storage_roots
      storage_roots
    end

    private

    # The attach's machine-facing half: gate the machine, resolve the root the
    # HOST reported, mount the ISO and move the DVD first through the holding
    # node's client. Answers the read server so a caller needing the machine
    # afterwards never re-reads it.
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
      # The ride just proved this node serves the machine; power requests
      # after the ride reach it without paying the endpoint-read dead end.
      # The route is a cluster mechanism — a stand-alone resource has no role
      # ladder behind the name, and caching there would dial through one.
      cache_cluster_route(vm_id, node) if node.present? && cluster_endpoint?
      server
    end

    # The ride's machine gate: fog's own state read decides power (measured:
    # Set-VMDvdDrive refuses a running machine) — the real read, never the
    # claim-backed stand-in. The row's computer_name names the node every
    # step dials through.
    def bootdisk_ride_check!(vm_id)
      server = find_real_vm_by_uuid(vm_id)
      raise ForemanHyperv::OperationRefused, format(BOOTDISK_NO_MACHINE_REFUSAL, vm_id: vm_id) unless server

      state = server.state
      raise ForemanHyperv::OperationRefused, format(BOOTDISK_POWER_REFUSAL, state: state.inspect) if state != :Off

      server
    end

    # The client whose WinRM endpoint IS the node holding the machine: fog
    # models carry the client they were read through.
    def bootdisk_node_client(server)
      (server.respond_to?(:service) ? server.service : nil) || client
    end

    # A machine reporting Secure Boot gets the certificate-authority template
    # switched in the same compound write.
    def bootdisk_secure_boot_template(server)
      server.foreman_firmware_type == 'uefi_secure_boot' ? 'MicrosoftUEFICertificateAuthority' : nil
    end

    # The storage_id must be a root the HOST reported (fail-closed, matched
    # case- and trailing-separator-insensitively); the host's spelling is what
    # downstream joins use.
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

    # Blank storage_id rides the machine's own placement: the longest
    # host-reported root its config path sits under (separator-bounded so
    # Volume1 never answers for Volume10), else the endpoint default root.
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

    def hypervisor_vm_path
      hypervisor.virtual_machine_path.to_s
    rescue StandardError
      ''
    end

    # Past the configured megabyte threshold the multi-minute pull moves to an
    # async task, and the cache entry is the ride claim. A dispatch failure
    # answers false and the sync pull proceeds: async is an optimization, never
    # a new single point of failure.
    def bootdisk_ticket_async?(vm_id, staged, target:, root:, node:)
      limit = Setting[:hyperv_bootdisk_async_pull_mb].to_i
      return false if limit <= 0 || staged.bytes <= limit.megabytes

      key = bootdisk_ticket_key(vm_id)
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

    # The host-side path: the host-reported root joined to a name validated
    # bare by bootdisk_filename! — the single backslash is the whole join.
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

    # The drive reads answer nil, one bare Hash, or an Array (all measured);
    # normalizing once here is the honest fix.
    def dvd_drive_list(answer)
      case answer
      when nil then []
      when Array then answer
      else [answer]
      end
    end
  end
end
