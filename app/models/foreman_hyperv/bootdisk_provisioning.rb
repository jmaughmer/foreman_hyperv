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
      N_('The boot disk cannot be attached while the machine is %{state}: ' \
         'setting a DVD image and moving the boot order both require the ' \
         'machine powered off. Nothing was changed.')

    BOOTDISK_NO_MACHINE_REFUSAL =
      N_('The boot disk ride is refused: no virtual machine %{vm_id} answers on this ' \
         'resource (the catalog does not hold it and the cluster-owner lookup found ' \
         'nothing). Nothing was transferred or changed.')

    BOOTDISK_NO_ROOTS_WARNING =
      N_('The boot disk file cannot be deleted: the host reported no storage ' \
         'roots, so the sweep had nowhere to look. The file is left in place and ' \
         'the build proceeds.')

    BOOTDISK_TRANSFER_FAILED =
      N_('The boot disk ISO did not reach the host: the host reported receiving ' \
         '%{received} bytes of the %{requested} it was asked to fetch. Nothing ' \
         'was attached; the build is aborted rather than left to hang on a missing disc.')

    BOOTDISK_CLAIM_GONE_REFUSAL =
      N_('The boot disk transfer\'s claim expired or was retired before the task ran; rebuild the host')

    # Put the generated ISO on the host's storage. The file rides, it is not
    # pushed: stage under a one-shot nonce, the host pulls and verifies status,
    # size and sha256 before the final name. Answers the byte count.
    def iso_upload(isofile, vm_id, options = {})
      storage_id = options[:storage_id]
      raise ArgumentError, _('iso_upload requires the generated ISO file') if isofile.blank? || !File.file?(isofile)
      raise ArgumentError, _('iso_upload requires a virtual machine id') if vm_id.blank?

      # The SCVMM create is async and the machine may not have materialized:
      # the handoff is unconditional — the pull waits for the finish
      # marker, and this request stages and answers, never polls.
      return scvmm_iso_handoff(isofile, vm_id, storage_id) if scvmm_management?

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

        received = node_client.fetch_url_to_path(url: staged.url, path: target, sha256: staged.sha256,
                                                 size: staged.bytes, computer_name: node,
                                                 ca_thumbprint: ForemanHyperv::BootdiskTransfer.ca_thumbprint!)
        unless received == staged.bytes
          raise ForemanHyperv::OperationRefused.new(BOOTDISK_TRANSFER_FAILED,
                                                    requested: sanitize_text(staged.bytes),
                                                    received: sanitize_text(received.inspect))
        end
        staged.bytes
      ensure
        ForemanHyperv::BootdiskTransfer.discard(nonce) if nonce && !handed_off
      end
    end

    # The task side: download the ISO and mount it, and only then release the ticket, so a power
    # step that comes earlier waits instead of booting without media. A task whose ticket is
    # gone refuses. The staged file is always removed. A failure releases the ticket and raises,
    # so the build can be retried.
    def bootdisk_finish_pull(ticket_key)
      raw = Rails.cache.read(ticket_key)
      raise ForemanHyperv::OperationRefused, BOOTDISK_CLAIM_GONE_REFUSAL if raw.blank?

      ticket = raw.with_indifferent_access
      # The SCVMM pull resolves its own world: the finish marker gates
      # it, the machine's Off state is its gate, and the placement resolves
      # HERE — the request that staged the bytes never resolved it.
      ticket = scvmm_bootdisk_resolve_ticket(ticket) if scvmm_management?

      server = bootdisk_find_machine(ticket[:vm_id])
      return bootdisk_refuse_missing_machine!(ticket) if server.nil?

      vm_id = ticket[:vm_id]
      # The ticket holds the id from the create, which for SCVMM is the SCVMM id. The machine
      # now has its Hyper-V id, and the attach needs that one. The ticket keys stay on the old
      # id.
      attach_vm_id = server.id
      disk_name = bootdisk_filename!(ticket[:target].to_s.split('\\').last.to_s, 'iso_attach')
      begin
        bootdisk_pull_staged!(server, ticket)
        # The claim stays live through the attach. The SCVMM pull's resolve
        # already ran the ride's gate; the direct pull's gate rides the attach.
        gated = scvmm_management? ? server : nil
        server = attach_bootdisk_iso(disk_name, attach_vm_id, storage_id: ticket[:root], server: gated)
        # Release the ticket first, then read the power mark: a power step that comes later
        # starts the machine itself. The read must stay inside the begin, because the ensure
        # deletes the mark.
        Rails.cache.delete(ticket_key)
        Rails.cache.delete(bootdisk_task_key(vm_id))
        power_requested = Rails.cache.read(bootdisk_power_key(vm_id))
        Rails.cache.delete(bootdisk_power_key(vm_id))
      ensure
        release_bootdisk_claim(vm_id)
      end
      bootdisk_power_after_pull(server, power_requested, vm_id, attach_vm_id)
      true
    end

    # The held power-on, if the host still builds; otherwise the disc is ejected and the machine
    # stays off. Without a host (a bare compute resource create) the machine starts.
    def bootdisk_power_after_pull(server, power_requested, claim_id, attach_id)
      return unless power_requested

      host = Host::Managed.where(compute_resource_id: id,
                                 uuid: [claim_id.to_s, attach_id.to_s].uniq).first
      if host && !host.build?
        logger.info "Hyperv #{name}: the host for #{attach_id} left build mode; the boot disk is ejected " \
                    'and the machine stays as it is'
        iso_detach(attach_id)
        return
      end

      server&.start
    end

    # A start during a transfer would boot without media, so it is held back and the task starts
    # the machine. The mark has its own key. true means held back: when the transfer fails, the
    # start is dropped and the retry does it.
    def start_vm(uuid)
      return super if live_bootdisk_ticket(uuid).blank?

      # The power mark rides the ticket's own key space: a reconciled machine
      # looks the claim up by its VMId, and the mark must land where the pull
      # reads it.
      canonical = canonical_bootdisk_id(uuid)
      Rails.cache.write(bootdisk_power_key(canonical), true, expires_in: BootdiskTickets::BOOTDISK_TICKET_TTL)
      # The second read is the guard: the ticket can die between the mark and
      # the trust (a stopped or paused task retires its claim on sight).
      if live_bootdisk_ticket(uuid).blank?
        Rails.cache.delete(bootdisk_power_key(canonical))
        return super
      end

      logger.info "Hyperv #{name}: the boot disk transfer owns #{uuid}; it answers for the power-on"
      true
    end

    # Mount the transferred ISO and move the DVD first in one shell. Off
    # required; the call rides the holding node.
    def iso_attach(filename, vm_id, options = {})
      storage_id = options[:storage_id]
      # NOT named `name`: a local by that word shadows ComputeResource#name
      # for the whole method body, corrupting the log line below.
      disk_name = bootdisk_filename!(filename, 'iso_attach')
      raise ArgumentError, _('iso_attach requires a virtual machine id') if vm_id.blank?

      if live_bootdisk_ticket(vm_id).present?
        logger.info "Hyperv #{name}: an async boot disk transfer owns #{vm_id}; it attaches under itself"
        return true
      end

      attach_bootdisk_iso(disk_name, vm_id, storage_id: storage_id)
      true
    end

    # Ejects the disc and always answers true: core fails the save of /unattended/built on
    # false. Errors are logged; only a blank id raises.
    def iso_detach(vm_id)
      raise ArgumentError, _('iso_detach requires a virtual machine id') if vm_id.blank?

      begin
        if live_bootdisk_ticket(vm_id).present?
          logger.info "Hyperv #{name}: an async boot disk transfer owns #{vm_id}; the eject waits for it"
          return true
        end

        eject_loaded_drives(vm_id)
        true
      rescue StandardError => e
        logger.warn "Hyperv #{name}: bootdisk iso_detach for #{vm_id} refused (#{e.message}); the build proceeds"
        true
      end
    end

    # Sweep the basename from the host-reported roots and ALWAYS answer true
    # (a raise wedges the machine in build mode). Absence is the common answer.
    def iso_delete(isofile, vm_id)
      if isofile.blank?
        logger.info "Hyperv #{name}: bootdisk iso_delete received no file for #{vm_id}; nothing to sweep"
        return true
      end
      disk_name = bootdisk_filename!(File.basename(isofile.to_s), 'iso_delete')
      raise ArgumentError, _('iso_delete requires a virtual machine id') if vm_id.blank?

      if live_bootdisk_ticket(vm_id).present?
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
        sweep_client, sweep_node = bootdisk_sweep_target(vm_id)
        answers = sweep_client.remove_files(targets: targets, computer_name: sweep_node)
        Array(answers).each_with_index do |result, index|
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

    def bootdisk_storage_roots
      storage_roots
    end

    # The form's choices: the roots as storage-domain rows, so the dropdown
    # can show free space where a row names it (the label helper degrades to
    # the bare root when none does). The VALUE stays the root — the bootdisk
    # seam's attribution reads it.
    def bootdisk_storage_choices
      bootdisk_storage_roots.map { |root| Hyperv::ApiStorageDomain.new(root, root, nil, nil, nil) }
    end

    private

    # The claim's machine, read for real: a vanished machine answers nil so the
    # caller's refusal is reachable instead of the raise traveling untyped.
    def bootdisk_find_machine(vm_id)
      find_real_vm_by_uuid(vm_id)
    rescue ActiveRecord::RecordNotFound, Fog::Errors::NotFound
      nil
    end

    # The attach's machine-facing half: gate the machine (or take the caller's
    # gated machine), resolve the root, mount the ISO, move the DVD.
    def attach_bootdisk_iso(disk_name, vm_id, storage_id:, server: nil)
      server ||= bootdisk_ride_check!(vm_id)
      roots = storage_roots
      root = if storage_id.blank?
               bootdisk_placement_root!(server, 'iso_attach', 'attached', roots)
             else
               bootdisk_storage_root!(storage_id, 'iso_attach', 'attached', roots)
             end
      node = reading_node(server)
      node_client = bootdisk_node_client(server)
      path = bootdisk_host_path(root, disk_name)

      node_client.attach_vm_boot_dvd(vm_id: vm_id, path: path,
                                     secure_boot_template: bootdisk_secure_boot_template(server),
                                     computer_name: node)
      # The eject looks for THIS path: recording it is what keeps the eject
      # off operator media. Best effort — a cache that cannot record falls
      # back to the shape rule at eject time.
      record_bootdisk_attach_path(vm_id, path)
      # The ride just proved this node serves the machine; power requests
      # after the ride reach it without paying the endpoint-read dead end.
      # The route is a cluster mechanism — a stand-alone resource has no role
      # ladder behind the name to dial; SCVMM's control plane names it instead.
      cache_cluster_route(vm_id, node) if node.present? && !scvmm_management? && cluster_endpoint?
      server
    end

    # The eject's needle: the exact host path the attach mounted, recorded so
    # the eject never has to guess which loaded disc is the boot disk.
    def record_bootdisk_attach_path(vm_id, path)
      Rails.cache.write(bootdisk_attach_key(vm_id), path, expires_in: BootdiskTickets::BOOTDISK_ATTACH_TTL)
    rescue StandardError => e
      logger.warn "Hyperv #{name}: the boot disk attach path could not be recorded for #{vm_id} (#{e.message}); " \
                  'the eject falls back to the bootdisk shape rule'
    end

    # Copies the ISO to the node that holds the machine now, which may not be the one in the
    # ticket. Errors raise, and the caller releases the ticket. The staged file is always
    # removed.
    def bootdisk_pull_staged!(server, ticket)
      node_client = bootdisk_node_client(server)
      received = node_client.fetch_url_to_path(url: ticket[:url], path: ticket[:target],
                                               sha256: ticket[:sha256], size: ticket[:bytes],
                                               computer_name: reading_node(server).presence || ticket[:node],
                                               ca_thumbprint: ForemanHyperv::BootdiskTransfer.ca_thumbprint!)
      return if received == ticket[:bytes].to_i

      raise ForemanHyperv::OperationRefused.new(BOOTDISK_TRANSFER_FAILED,
                                                requested: sanitize_text(ticket[:bytes]),
                                                received: sanitize_text(received.inspect))
    ensure
      ForemanHyperv::BootdiskTransfer.discard(ticket[:nonce])
    end

    # The client whose WinRM endpoint IS the node holding the machine: fog
    # models carry the client they were read through.
    def bootdisk_node_client(server)
      # fog models always carry the client they were read through; one that
      # does not answer the vocabulary at all can only have been read through
      # the endpoint, and the endpoint client is the honest carrier for it.
      return client unless server.respond_to?(:service)

      server.service || client
    end

    # The node to clean up on: an ISO may be on the local storage of that node. When the machine
    # does not answer, the endpoint is used and that is logged.
    def bootdisk_sweep_target(vm_id)
      server = bootdisk_find_machine(vm_id)
      if server.nil?
        logger.info "Hyperv #{name}: bootdisk iso_delete: no machine #{vm_id} answers; the endpoint sweep runs"
        return [client, nil]
      end

      [bootdisk_node_client(server), reading_node(server)]
    end

    # A machine reporting Secure Boot gets the certificate-authority template
    # switched in the same compound write.
    def bootdisk_secure_boot_template(server)
      server.foreman_firmware_type == 'uefi_secure_boot' ? 'MicrosoftUEFICertificateAuthority' : nil
    end

    # The storage_id must be a root the host reported or a path below one; case and a final
    # separator do not matter. An exact match answers the host's spelling.
    def bootdisk_storage_root!(storage_id, step, phase, roots)
      asked = storage_id.to_s.strip.chomp('\\')
      reported = roots.to_a
      exact = reported.find { |root| root.to_s.chomp('\\').casecmp(asked).zero? }
      return exact.to_s.chomp('\\') if exact
      # Containment: the asked path sits under a reported root — root plus a
      # separator, so a sibling spelling (Volume1x) never matches (Volume1).
      return asked if reported.any? do |root|
        asked.downcase.start_with?("#{root.to_s.chomp('\\').downcase}\\")
      end

      raise ArgumentError, format(
        _('%{step}: storage_id %{storage_id} is not a storage root the host reported %{roots}. ' \
          'Nothing was %{phase}.'),
        step: step, storage_id: storage_id.inspect, roots: reported.inspect, phase: phase
      )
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
        _('%{step}: no storage id was given, the machine path %{path} sits under no reported root, ' \
          'and the endpoint default %{default} is not one of %{roots}. Nothing was %{phase}.'),
        step: step, path: path.inspect, default: default.inspect, roots: roots.to_a.inspect, phase: phase
      )
    end

    def hypervisor_vm_path
      hypervisor.virtual_machine_path.to_s
    rescue StandardError
      ''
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
      raise ArgumentError, format(_('%{step} requires a filename'), step: step) if name.blank?
      if name.include?('\\') || name.include?('/') || name == '.' || name == '..'
        raise ArgumentError,
              format(_('%{step} received %{name}, which is not a bare filename'), step: step, name: name.inspect)
      end

      name
    end
  end
end
