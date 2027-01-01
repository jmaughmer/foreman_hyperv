# frozen_string_literal: true

module ForemanHyperv
  # Unattended boot-disk lifecycle: stage ISO for host pull, mount once, then detach/delete.
  module BootdiskProvisioning
    BOOTDISK_POWER_REFUSAL =
      N_('The boot disk cannot be attached while the machine is %{state}: ' \
         'setting a DVD image and moving the boot order both require the ' \
         'machine powered off. Nothing was changed.')

    BOOTDISK_NO_MACHINE_REFUSAL =
      N_('The boot disk transfer is refused: no virtual machine %{vm_id} answers on this ' \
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

    def bootdisk_ride
      @bootdisk_ride ||= ForemanHyperv::BootdiskRide.new(self)
    end

    def direct_bootdisk_ride_check!(vm_id)
      server = bootdisk_find_machine(vm_id)
      unless server
        raise ForemanHyperv::OperationRefused.new(BOOTDISK_NO_MACHINE_REFUSAL,
                                                  vm_id: sanitize_text(vm_id))
      end

      state = server.state
      if state != :Off
        raise ForemanHyperv::OperationRefused.new(BOOTDISK_POWER_REFUSAL,
                                                  state: sanitize_text(state.inspect))
      end

      server
    end

    # Stages the ISO under a one-shot nonce so the host pulls and verifies it.
    def iso_upload(isofile, vm_id, options = {})
      storage_id = options[:storage_id]
      raise ArgumentError, _('iso_upload requires the generated ISO file') if isofile.blank? || !File.file?(isofile)
      raise ArgumentError, _('iso_upload requires a virtual machine id') if vm_id.blank?

      # SCVMM creates are async, so bootdisk pulls always hand off to the task.
      job_id = options[:job_id] || options['job_id']
      return scvmm_iso_handoff(isofile, vm_id, storage_id, job_id: job_id) if scvmm_management?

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
        staged = ForemanHyperv::BootdiskTransfer.stage(isofile)
        nonce = staged.nonce
        target = bootdisk_host_path(root, File.basename(isofile))
        limit = Setting[:hyperv_bootdisk_async_pull_mb].to_i
        if limit.positive? && staged.bytes > limit.megabytes
          handed_off = bootdisk_ride.claim(vm_id, bootdisk_ticket_payload(vm_id, staged, target: target, root: root,
                                                                                         node: node))
        end
        return staged.bytes if handed_off

        note_bootdisk_file([vm_id], target, node)
        received = node_client.fetch_url_to_path(url: staged.url, path: target, sha256: staged.sha256,
                                                 size: staged.bytes, computer_name: node, **bootdisk_fetch_root(target),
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

    # The machine is there before a direct transfer is dispatched, so nothing waits.
    def direct_bootdisk_wait_state(_ticket_key, _claim_token, _last)
      { 'state' => 'ended' }
    end

    # Task entrypoint: pull, attach, release ticket, then apply any held power-on.
    def bootdisk_finish_pull(ticket_key, claim_token)
      ticket = nil
      server = vm_id = attach_vm_id = nil
      bootdisk_ride.finish(ticket_key, claim_token) do |claimed|
        ticket = claimed
        # Check that SCVMM finished the machine and resolve placement before pulling.
        ticket = scvmm_bootdisk_resolve_ticket(ticket) if scvmm_management?

        server = ticket[:__probed_server] || bootdisk_find_machine(ticket[:vm_id])
        if server.nil?
          raise ForemanHyperv::OperationRefused.new(BOOTDISK_NO_MACHINE_REFUSAL,
                                                    vm_id: sanitize_text(ticket[:vm_id]))
        end

        vm_id = ticket[:vm_id]
        # Attach uses the Hyper-V VMId; ticket keys remain under the original create id.
        attach_vm_id = server.id
        disk_name = bootdisk_filename!(ticket[:target].to_s.split('\\').last.to_s, 'iso_attach')
        note_bootdisk_file([vm_id, attach_vm_id], ticket[:target], reading_node(server))
        bootdisk_pull_staged!(server, ticket)
        # In SCVMM mode the machine is checked already; in direct mode the attach checks it.
        gated = scvmm_management? ? server : nil
        server = attach_bootdisk_iso(disk_name, attach_vm_id, storage_id: ticket[:root], server: gated)
        true
      rescue StandardError
        sweep_orphaned_bootdisk(attach_vm_id, ticket[:target], server) if attach_vm_id
        raise
      end
      bootdisk_power_after_pull(server, ticket.power_requested, vm_id, attach_vm_id)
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
      invalidate_power_window
    end

    # Defers start_vm while a bootdisk transfer ticket is active so the VM never boots without media.
    def start_vm(uuid)
      deferred = bootdisk_ride.defer_power(uuid)
      return super unless deferred

      if deferred == :unsafe
        safe_uuid = ForemanHyperv::Text.sanitize(uuid)
        logger.error "Hyperv #{name}: the boot disk claim cache could not record deferred power-on " \
                     "for #{safe_uuid}; refusing the power step"
        raise ForemanHyperv::OperationRefused.new(
          _('The boot disk transfer could not record deferred power-on for %{vm_id}: ' \
            'the claim cache could not safely record it.'),
          vm_id: safe_uuid
        )
      end

      logger.info "Hyperv #{name}: the boot disk transfer owns #{ForemanHyperv::Text.sanitize(uuid)}; " \
                  'it answers for the power-on'
      true
    end

    # Mounts the transferred ISO and makes the DVD drive the first boot device, on the node that has
    # the machine. It must be off.
    def iso_attach(filename, vm_id, options = {})
      storage_id = options[:storage_id]
      # NOT named `name`: a local by that word shadows ComputeResource#name
      # for the whole method body, corrupting the log line below.
      disk_name = bootdisk_filename!(filename, 'iso_attach')
      raise ArgumentError, _('iso_attach requires a virtual machine id') if vm_id.blank?

      if bootdisk_ride.active?(vm_id).present?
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
        if bootdisk_ride.active?(vm_id).present?
          logger.info "Hyperv #{name}: an async boot disk transfer owns #{vm_id}; the eject waits for it"
          return true
        end

        eject_loaded_drives(vm_id)
        true
      rescue StandardError => e
        logger.warn "Hyperv #{name}: bootdisk iso_detach for #{ForemanHyperv::Text.sanitize(vm_id)} refused " \
                    "(#{ForemanHyperv::Text.sanitize(e.message)}); the build proceeds"
        true
      end
    end

    # Sweep the basename from the host-reported roots and ALWAYS answer true
    # (a raise wedges the machine in build mode). Absence is the common answer.
    def iso_delete(isofile, vm_id)
      if isofile.blank?
        logger.info "Hyperv #{name}: bootdisk iso_delete received no file for " \
                    "#{ForemanHyperv::Text.sanitize(vm_id)}; nothing to sweep"
        return true
      end
      disk_name = bootdisk_filename!(File.basename(isofile.to_s), 'iso_delete')
      raise ArgumentError, _('iso_delete requires a virtual machine id') if vm_id.blank?

      if bootdisk_ride.active?(vm_id).present?
        logger.info "Hyperv #{name}: an async boot disk transfer owns #{vm_id}; the sweep waits for it"
        return true
      end

      begin
        targets = bootdisk_sweep_targets(vm_id, storage_roots, disk_name)
        if targets.empty?
          logger.warn "Hyperv #{name}: bootdisk iso_delete: #{BOOTDISK_NO_ROOTS_WARNING}"
          return true
        end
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
            logger.debug "Hyperv #{name}: bootdisk iso_delete: #{ForemanHyperv::Text.sanitize(path)} was not there"
          end
        end
        failed = Array(answers).any? { |answer| answer.is_a?(Hash) && answer.with_indifferent_access[:error].present? }
        bootdisk_ride.forget_file(vm_id) unless failed
      rescue StandardError => e
        logger.warn "Hyperv #{name}: bootdisk iso_delete for #{ForemanHyperv::Text.sanitize(vm_id)} failed " \
                    "(#{ForemanHyperv::Text.sanitize(e.message)}); the build proceeds"
      end
      true
    end

    def direct_bootdisk_storage_choices
      storage_roots.map { |root| Hyperv::ApiStorageDomain.new(root, root, nil, nil, nil) }
    end

    private

    def bootdisk_ticket_payload(vm_id, staged, target:, root:, node:)
      { vm_id: vm_id, url: staged.url, nonce: staged.nonce, sha256: staged.sha256,
        bytes: staged.bytes, target: target, root: root, node: node }
    end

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
                                     secure_boot_template: bootdisk_secure_boot_template(server, node_client, node),
                                     computer_name: node)
      record_bootdisk_attach_path(vm_id, path)
      # Warm the direct-cluster node route after a proven attach.
      cache_cluster_route(vm_id, node) if node.present? && !scvmm_management? && cluster_endpoint?
      # SCVMM must see the media, or its next edit works on an old model.
      scvmm_refresh_after_attach(vm_id) if scvmm_management?
      server
    end

    # The eject's needle: the exact host path the attach mounted, recorded so
    # the eject never has to guess which loaded disc is the boot disk.
    def record_bootdisk_attach_path(vm_id, path)
      bootdisk_ride.record_attach_path(vm_id, path)
    rescue StandardError => e
      logger.warn "Hyperv #{name}: the boot disk attach path could not be recorded for " \
                  "#{ForemanHyperv::Text.sanitize(vm_id)} (#{ForemanHyperv::Text.sanitize(e.message)}); " \
                  'the eject falls back to the bootdisk shape rule'
    end

    # Copies the ISO to the node that holds the machine now, which may not be the one in the
    # ticket. Errors raise, and the caller releases the ticket. The staged file is always
    # removed.
    def bootdisk_pull_staged!(server, ticket)
      node_client = bootdisk_node_client(server)
      target = ticket[:target].to_s
      received = node_client.fetch_url_to_path(url: ticket[:url], path: target,
                                               sha256: ticket[:sha256], size: ticket[:bytes],
                                               computer_name: reading_node(server).presence || ticket[:node],
                                               ca_thumbprint: ForemanHyperv::BootdiskTransfer.ca_thumbprint!,
                                               **bootdisk_fetch_root(target))
      return if received == ticket[:bytes].to_i

      raise ForemanHyperv::OperationRefused.new(BOOTDISK_TRANSFER_FAILED,
                                                requested: sanitize_text(ticket[:bytes]),
                                                received: sanitize_text(received.inspect))
    ensure
      ForemanHyperv::BootdiskTransfer.discard(ticket[:nonce])
    end

    # Windows parents need backslash splitting; a bare drive root is not a parent.
    def bootdisk_fetch_root(target)
      parent = target.to_s.rpartition('\\').first
      parent.include?('\\') ? { root: parent } : {}
    end

    # Returns the node client carried on the fog model, or the endpoint client.
    def direct_bootdisk_node_client(server)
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

    # Linux media needs this template when Secure Boot is on.
    def bootdisk_secure_boot_template(server, node_client, node)
      'MicrosoftUEFICertificateAuthority' if bootdisk_secure_boot?(server, node_client, node)
    end

    # SCVMM does not report Secure Boot, so the node is asked. Without an answer the machine keeps
    # its settings.
    def bootdisk_secure_boot?(server, node_client, node)
      return server.foreman_firmware_type == 'uefi_secure_boot' unless scvmm_management?
      return false if server.generation == :BIOS

      node_client.servers.new(id: server.id, computer_name: node, generation: :UEFI).firmware.secure_boot == :On
    rescue StandardError => e
      logger.warn "Hyperv #{name}: Secure Boot of #{ForemanHyperv::Text.sanitize(server.id)} could not be read " \
                  "(#{ForemanHyperv::Text.sanitize(e.message)}); its Secure Boot template stays as it is"
      false
    end

    # The storage_id must be a root the host reported or a path below one; case and a final
    # separator do not matter. An exact match answers the host's spelling.
    def bootdisk_storage_root!(storage_id, step, phase, roots)
      asked = storage_id.to_s.strip.chomp('\\')
      if asked.split(%r{[\\/]}).include?('..') || asked.include?('/') || storage_id.to_s.match?(/[\x00-\x1f]/)
        raise ArgumentError, format(
          _('%{step}: storage_id %{storage_id} contains a traversal segment, forward slash, or control character. ' \
            'Nothing was %{phase}.'),
          step: step, storage_id: storage_id.inspect, phase: phase
        )
      end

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

    # Picks the longest host-reported root containing the VM path, or the default root.
    def direct_bootdisk_placement_root!(server, step, phase, roots)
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
