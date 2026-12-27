# frozen_string_literal: true

module ForemanHyperv
  # SCVMM boot-disk coordination: transfers and attaches on the owning node,
  # then refreshes SCVMM. Delegates to super in direct mode.
  module ScvmmBootdisk
    SCVMM_NODE_UNADDRESSED_REFUSAL =
      N_('Refusing to address cluster node %{node}: the SCVMM fabric names ' \
         'no host for it (no FQDN, no computer name), and the SCVMM server ' \
         'answers no cluster network-interface read to fall back on. A ' \
         'hyperv_node_overrides entry naming the node carries the data ' \
         'plane there. No node operation was attempted.')

    SCVMM_HOSTING_ROOT_REFUSAL =
      N_('%{step}: the machine reports no usable storage root: its path ' \
         '%{path} sits under no drive-rooted directory, so the boot disk ' \
         'has no provable home beside its config. Nothing was %{phase}.')

    SCVMM_ATTACH_SYNC_REFUSAL =
      N_('The boot disk attached, but the SCVMM control plane could not ' \
         're-read the machine to sync its model (%{error}): SCVMM may ' \
         'still read the machine as having no media. The build retries ' \
         'rather than ride on a drifted model.')

    SCVMM_FINISH_WAIT_SLACK = 300
    SCVMM_RIDE_POLL_INTERVAL = 5
    SCVMM_FALLBACK_PROBE_INTERVAL = 30

    SCVMM_FINISH_FAILED_REFUSAL =
      N_('The boot disk ride aborted: the SCVMM create it waits on ended ' \
         'without a finished machine (%{error}). The build retries rather ' \
         'than attach to a machine the control plane never completed.')

    SCVMM_BOOTDISK_SETTLE_REFUSAL =
      N_('The boot disk ride waited for the SCVMM create to finish, but the machine ' \
         'did not reach a usable state within %{ceiling}. The create job may ' \
         'still be running or may have failed; its outcome is for the operator ' \
         'to check. Nothing was attached or changed.')

    SCVMM_UNUSABLE_MACHINE_STATUSES = %w[creationfailed missing unsupported].freeze

    SCVMM_MACHINE_STATUS_REFUSAL =
      N_('The boot disk ride refused the machine: the SCVMM server reports the machine %{vm_id} ' \
         'status as %{status} — a machine in that state cannot carry a build. Nothing was ' \
         'attached or changed.')

    BOOTDISK_HANDOFF_REFUSAL =
      N_('The boot disk transfer task could not start; the staged image was ' \
         'discarded and nothing was asked of the Hyper-V host. Retry the build ' \
         '— the transfer runs as its own task.')

    def bootdisk_ride_check!(vm_id)
      return super unless scvmm_management?

      marker = scvmm_wait_finish_ready(vm_id)
      server = marker.is_a?(Hash) ? marker['server'] : nil
      server ||= scvmm_bootdisk_probe_machine(vm_id)
      unless server
        raise ForemanHyperv::OperationRefused.new(BootdiskProvisioning::BOOTDISK_NO_MACHINE_REFUSAL,
                                                  vm_id: sanitize_text(vm_id))
      end

      scvmm_refuse_unusable_machine!(vm_id, server)
      return server if server.state == :Off
      if server.state
        raise ForemanHyperv::OperationRefused.new(BootdiskProvisioning::BOOTDISK_POWER_REFUSAL,
                                                  state: sanitize_text(server.state.inspect))
      end

      raise ForemanHyperv::OperationRefused.new(SCVMM_BOOTDISK_SETTLE_REFUSAL,
                                                ceiling: effective_scvmm_job_timeout + SCVMM_FINISH_WAIT_SLACK)
    end

    def scvmm_refuse_unusable_machine!(vm_id, server)
      status = server.scvmm_status.to_s.strip.downcase
      return unless SCVMM_UNUSABLE_MACHINE_STATUSES.include?(status)

      raise ForemanHyperv::OperationRefused.new(SCVMM_MACHINE_STATUS_REFUSAL,
                                                vm_id: sanitize_text(vm_id),
                                                status: sanitize_text(server.scvmm_status))
    end

    # Resolves placement and identity alias inside the pull task once the machine exists.
    def scvmm_bootdisk_resolve_ticket(ticket)
      scvmm_id = bootdisk_ride.canonical_id(ticket[:scvmm_id].presence || ticket[:vm_id])
      server = bootdisk_ride_check!(scvmm_id)
      bootdisk_ride.write_alias(server.id, scvmm_id)
      roots = storage_roots
      root = if ticket[:storage_id].blank?
               bootdisk_placement_root!(server, 'bootdisk_pull', 'transferred', roots)
             else
               bootdisk_storage_root!(ticket[:storage_id], 'bootdisk_pull', 'transferred', roots)
             end
      ticket.merge!(target: bootdisk_host_path(root, ticket[:iso_filename].to_s),
                    root: root, node: reading_node(server), __probed_server: server)
    end

    # Stages the ISO and hands off immediately so HTTP requests never wait on SCVMM placement.
    def scvmm_iso_handoff(isofile, vm_id, storage_id)
      ForemanHyperv::BootdiskTransfer.ensure_roots!
      staged = ForemanHyperv::BootdiskTransfer.stage(isofile, machine: vm_id)
      handed_off = false
      begin
        claimed = bootdisk_ride.claim(vm_id, bootdisk_scvmm_ticket_payload(isofile, vm_id, staged, storage_id))
        raise ForemanHyperv::OperationRefused, format(_(BOOTDISK_HANDOFF_REFUSAL)) unless claimed

        handed_off = true
        staged.bytes
      ensure
        ForemanHyperv::BootdiskTransfer.discard(staged.nonce) unless handed_off
      end
    end

    def bootdisk_scvmm_ticket_payload(isofile, vm_id, staged, storage_id)
      { vm_id: vm_id, scvmm_id: vm_id, storage_id: storage_id.presence,
        iso_filename: File.basename(isofile), url: staged.url, nonce: staged.nonce,
        sha256: staged.sha256, bytes: staged.bytes }
    end

    # Polls the finish marker on a 5s tick; falls back to a remote SCVMM probe at most every 30s.
    def scvmm_wait_finish_ready(scvmm_id)
      ceiling = effective_scvmm_job_timeout + SCVMM_FINISH_WAIT_SLACK
      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + ceiling
      last_probe_at = nil
      loop do
        marker = scvmm_job_completion.read_ready(scvmm_id)
        if marker.is_a?(Hash) && marker['state'] == 'ready'
          return marker
        elsif marker.is_a?(Hash) && marker['state'] == 'failed'
          raise ForemanHyperv::OperationRefused.new(SCVMM_FINISH_FAILED_REFUSAL,
                                                    error: sanitize_text(marker['error'].to_s))
        end

        now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        if last_probe_at.nil? || now - last_probe_at >= SCVMM_FALLBACK_PROBE_INTERVAL
          server = scvmm_bootdisk_probe_machine(scvmm_id)
          last_probe_at = now
          return { 'state' => 'ready', 'vm_id' => server.id, 'server' => server } if server && server.state == :Off
        end

        raise ForemanHyperv::OperationRefused.new(SCVMM_BOOTDISK_SETTLE_REFUSAL, ceiling: ceiling) if now >= deadline

        sleep SCVMM_RIDE_POLL_INTERVAL
      end
    end

    def bootdisk_storage_choices
      return super unless scvmm_management?

      choices = {}
      scvmm_csvs.each do |csv|
        root = scvmm_csv_root(csv)
        next if root.nil?

        root = normalize_windows_path(root)
        next if root.empty?

        choices[root] ||= Hyperv::ApiStorageDomain.new(root, root, csv[:capacity], csv[:free_space], nil)
      end
      choices.values
    rescue StandardError => e
      logger.warn "Hyperv #{name}: the SCVMM fabric could not name storage choices (#{e.class}); " \
                  'the dropdown answers no choices until it can be read'
      []
    end

    private

    def scvmm_bootdisk_probe_machine(vm_id)
      bootdisk_find_machine(vm_id)
    rescue StandardError => e
      logger.warn "Hyperv #{name}: the SCVMM bootdisk wait could not read the machine (#{e.class}); keeps waiting"
      nil
    end

    def node_endpoint(node_name)
      return super unless scvmm_management?

      override = node_override(node_name)
      if override
        override_host, override_port = Fog::Hyperv::Utils::HostInput.split_host_port(override)
        return compose_node_endpoint(override_host, override_port)
      end

      identity_host, identity_port = scvmm_node_identity(node_name)
      compose_node_endpoint(identity_host, identity_port)
    end

    # Direct node data plane; SCVMM options stay on the primary client only.
    def bootdisk_node_client(server)
      return super unless scvmm_management?

      client_for_node(reading_node(server))
    end

    def storage_roots
      return super unless scvmm_management?

      scvmm_storage_roots
    end

    def bootdisk_placement_root!(server, step, phase, _roots)
      return super unless scvmm_management?

      scvmm_hosting_root!(server, step, phase)
    end

    # SCVMM must refresh after attach so its model sees the mounted media.
    def attach_bootdisk_iso(disk_name, vm_id, storage_id:, server: nil)
      attached = super
      return attached unless scvmm_management?

      scvmm_refresh_after_attach(vm_id)
      attached
    end

    # Refresh after eject warns only so /unattended/built never fails on it.
    def eject_loaded_drive(node_client, node, vm_id, drive)
      super
      return unless scvmm_management?

      scvmm_refresh_after_eject(vm_id)
    end

    def scvmm_node_identity(node_name)
      asked = node_name.to_s.strip.downcase
      host = scvmm_hosts.find { |row| scvmm_host_row_names?(row, asked) }
      return [host[:fqdn].to_s.strip, nil] if host && host[:fqdn].to_s.strip.present?
      return [host[:computer_name].to_s.strip, nil] if host && host[:computer_name].to_s.strip.present?

      raise ForemanHyperv::OperationRefused.new(SCVMM_NODE_UNADDRESSED_REFUSAL,
                                                node: sanitize_text(node_name))
    end

    def scvmm_host_row_names?(row, asked)
      return false if asked.empty?

      %i[computer_name name fqdn].any? { |key| scvmm_host_label_matches?(row[key], asked) }
    end

    # Short-name fallback excludes IPv4 literals so "192" never matches.
    def scvmm_host_label_matches?(value, asked)
      value = value.to_s.strip.downcase
      return false if value.empty?
      return value == asked if plain_ipv4?(value) || plain_ipv4?(asked)

      value == asked || value.split('.').first == asked.split('.').first
    end

    def scvmm_storage_roots
      scvmm_csvs.filter_map { |csv| scvmm_csv_root(csv) }
                .map { |root| normalize_windows_path(root) }
                .reject(&:empty?)
                .uniq
    rescue StandardError => e
      logger.warn "Hyperv #{name}: the SCVMM fabric could not name storage roots (#{e.class}); " \
                  'attribution fails closed until it can be read'
      []
    end

    def scvmm_hosting_root!(server, step, phase)
      raw_path = server.path.to_s
      path = normalize_windows_path(raw_path)
      parent = path.split('\\')[0..-2].to_a.join('\\')
      if raw_path.include?('/') || raw_path.match?(/[\x00-\x1f]/) || parent.split(%r{[\\/]}).include?('..')
        raise ArgumentError, format(_(SCVMM_HOSTING_ROOT_REFUSAL),
                                    step: step, path: server.path.inspect, phase: phase)
      end

      return parent if parent.match?(/\A[A-Za-z]:\\/)

      raise ArgumentError, format(_(SCVMM_HOSTING_ROOT_REFUSAL),
                                  step: step, path: server.path.inspect, phase: phase)
    end

    def scvmm_refresh_after_attach(vm_id)
      client.refresh_scvmm_vm(**{ id: vm_id, scvmm_id: cached_scvmm_id(vm_id) }.compact)
    rescue StandardError => e
      raise ForemanHyperv::OperationRefused, format(_(SCVMM_ATTACH_SYNC_REFUSAL), error: e.class)
    end

    def scvmm_refresh_after_eject(vm_id)
      client.refresh_scvmm_vm(**{ id: vm_id, scvmm_id: cached_scvmm_id(vm_id) }.compact)
    rescue StandardError => e
      logger.warn "Hyperv #{name}: the SCVMM control plane could not re-read #{vm_id} after the " \
                  "boot disk eject (#{e.class}); SCVMM's model may lag the node until it can"
    end
  end
end
