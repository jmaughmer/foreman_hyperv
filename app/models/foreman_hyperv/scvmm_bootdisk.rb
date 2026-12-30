# frozen_string_literal: true

module ForemanHyperv
  # SCVMM boot-disk coordination: transfers and attaches on the owning node,
  # then refreshes SCVMM.
  module ScvmmBootdisk
    SCVMM_HOSTING_ROOT_REFUSAL =
      N_('%{step}: the machine reports no usable storage root: its path ' \
         '%{path} sits under no drive-rooted directory, so the boot disk ' \
         'has no provable home beside its config. Nothing was %{phase}.')

    SCVMM_ATTACH_SYNC_REFUSAL =
      N_('The boot disk attached, but the SCVMM control plane could not ' \
         're-read the machine to sync its model (%{error}): SCVMM may ' \
         'still read the machine as having no media. The build tries again.')

    SCVMM_FINISH_WAIT_SLACK = 300
    SCVMM_FALLBACK_PROBE_INTERVAL = 30
    SCVMM_FINISH_TERMINAL_STATES = %w[ready failed finished].freeze

    SCVMM_FINISH_FAILED_REFUSAL =
      N_('The boot disk transfer stopped: the SCVMM create it waits for ended ' \
         'without a finished machine (%{error}).')

    SCVMM_NOT_READY_REFUSAL =
      N_('The boot disk cannot be attached: SCVMM has not finished the machine, or the machine ' \
         'is not off. The create job may still be running or may have failed; check it in ' \
         'SCVMM. Nothing was attached or changed.')

    SCVMM_UNUSABLE_MACHINE_STATUSES = %w[creationfailed missing unsupported].freeze

    SCVMM_MACHINE_STATUS_REFUSAL =
      N_('The boot disk transfer refused the machine: the SCVMM server reports the machine %{vm_id} ' \
         'status as %{status} — a machine in that state cannot carry a build. Nothing was ' \
         'attached or changed.')

    BOOTDISK_HANDOFF_REFUSAL =
      N_('The boot disk transfer task could not start; the staged image was ' \
         'discarded and nothing was asked of the Hyper-V host. Retry the build ' \
         '— the transfer runs as its own task.')

    def scvmm_bootdisk_ride_check!(vm_id, job_id: nil)
      ready = scvmm_finish_state(vm_id, job_id: job_id)
      raise ForemanHyperv::OperationRefused, _(SCVMM_NOT_READY_REFUSAL) unless ready

      server = ready['server'] || scvmm_bootdisk_probe_machine(vm_id)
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

      raise ForemanHyperv::OperationRefused, _(SCVMM_NOT_READY_REFUSAL)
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
      server = scvmm_bootdisk_ride_check!(scvmm_id, job_id: ticket[:job_id])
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
    def scvmm_iso_handoff(isofile, vm_id, storage_id, job_id: nil)
      ForemanHyperv::BootdiskTransfer.ensure_roots!
      staged = ForemanHyperv::BootdiskTransfer.stage(isofile)
      handed_off = false
      begin
        claimed = bootdisk_ride.claim(
          vm_id, bootdisk_scvmm_ticket_payload(isofile, vm_id, staged, storage_id, job_id: job_id)
        )
        raise ForemanHyperv::OperationRefused, format(_(BOOTDISK_HANDOFF_REFUSAL)) unless claimed

        handed_off = true
        staged.bytes
      ensure
        ForemanHyperv::BootdiskTransfer.discard(staged.nonce) unless handed_off
      end
    end

    def bootdisk_scvmm_ticket_payload(isofile, vm_id, staged, storage_id, job_id: nil)
      scvmm_id = bootdisk_ride.canonical_id(vm_id)
      # One snapshot keeps the job identity and deadline from the same state.
      marker = scvmm_job_completion.marker_snapshot(scvmm_id)
      # The create's explicit identity is authoritative. The pending marker
      # is only the legacy fallback; a terminal snapshot is retained so the
      # plan cannot mistake a pre-handoff result for a late result.
      pending = marker if marker['state'] == 'pending'
      handoff_terminal = marker.slice('state', 'job_id') if
        SCVMM_FINISH_TERMINAL_STATES.include?(marker['state'])
      create_job_id = job_id.presence || @scvmm_create_job_id
      job_id = create_job_id || (pending['job_id'] if pending && pending['job_id'].present?)
      matching_pending = pending && job_id.to_s == pending['job_id'].to_s
      deadline_at = matching_pending ? pending['deadline_at'] : nil
      { vm_id: vm_id, scvmm_id: vm_id, storage_id: storage_id.presence,
        iso_filename: File.basename(isofile), url: staged.url, nonce: staged.nonce,
        sha256: staged.sha256, bytes: staged.bytes, deadline_at: deadline_at, job_id: job_id,
        handoff_terminal: handoff_terminal }.compact
    end

    # One look for the waiting task, in plain values. The transfer makes the same check when it
    # starts, so it refuses whatever ended the wait here, and releases the claim and the ISO.
    def scvmm_bootdisk_wait_state(ticket_key, claim_token, last)
      last ||= {}
      ticket = bootdisk_ride.claimed(ticket_key, claim_token)
      return { 'state' => 'ended' } unless ticket

      scvmm_id = bootdisk_ride.canonical_id(ticket[:scvmm_id].presence || ticket[:vm_id])
      now = Time.now.to_i
      probe = now - last['probed_at'].to_i >= SCVMM_FALLBACK_PROBE_INTERVAL
      job_id = last['job_id'] || ticket[:job_id]
      marker = scvmm_job_completion.marker_snapshot(scvmm_id)
      # A terminal marker can appear after handoff. Capture its identity so
      # the terminal result is authenticated as belonging to this wait, but
      # never adopt the terminal snapshot already present at handoff.
      handoff_terminal = ticket[:handoff_terminal]
      stale_terminal = handoff_terminal && marker['state'] == handoff_terminal['state'] &&
                       marker['job_id'].to_s == handoff_terminal['job_id'].to_s
      job_id ||= marker['job_id'] if marker['job_id'].present? && !stale_terminal
      matching_marker = job_id.present? && marker['job_id'].to_s == job_id.to_s
      return { 'state' => 'ended' } if scvmm_finish_state(scvmm_id, probe: probe, job_id: job_id, marker: marker)

      # Only a marker for this job can supply its deadline. The ticket and the
      # previous poll retain the original deadline after a replacement/expiry.
      deadline = matching_marker ? marker['deadline_at'] : nil
      deadline ||= last['deadline_at'] || ticket[:deadline_at]
      deadline ||= now + effective_scvmm_job_timeout
      return { 'state' => 'ended' } if now >= deadline + SCVMM_FINISH_WAIT_SLACK

      { 'state' => 'waiting', 'job_id' => job_id, 'deadline_at' => deadline,
        'probed_at' => probe ? now : last['probed_at'] }.compact
    rescue ForemanHyperv::OperationRefused
      { 'state' => 'ended' }
    end

    # One check without waiting: the marker when the machine is ready, nil when it is not yet.
    # SCVMM reports a machine off before the job wait has finished it, so while the marker is
    # pending only the marker counts. A rebuild has none, and there a machine that is off is ready.
    def scvmm_finish_state(scvmm_id, probe: true, job_id: nil, marker: nil)
      marker = scvmm_job_completion.marker_snapshot(scvmm_id) if marker.nil?
      marker = {} unless marker.is_a?(Hash)
      # Every terminal state belongs to the job that wrote it. An unscoped
      # ticket cannot authenticate a tagged terminal marker, so ignore it;
      # an absent or legacy untagged marker still permits the machine fallback.
      if job_id.blank? && marker['job_id'].present? &&
         SCVMM_FINISH_TERMINAL_STATES.include?(marker['state'])
        return
      end
      return if marker.present? && job_id.present? && marker['job_id'].to_s != job_id.to_s
      return marker if marker['state'] == 'ready'

      if marker['state'] == 'failed'
        raise ForemanHyperv::OperationRefused.new(SCVMM_FINISH_FAILED_REFUSAL,
                                                  error: sanitize_text(marker['error'].to_s))
      end

      server = scvmm_bootdisk_probe_machine(scvmm_id) if probe
      return unless server

      scvmm_refuse_unusable_machine!(scvmm_id, server)
      { 'state' => 'ready', 'server' => server } if server.state == :Off && marker['state'] != 'pending'
    end

    def scvmm_bootdisk_storage_choices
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
