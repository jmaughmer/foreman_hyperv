# frozen_string_literal: true

module ForemanHyperv
  # The SCVMM arms of the bootdisk seam: the control plane owns the model,
  # the owning Hyper-V node owns the data plane. Every arm answers `super`
  # in direct mode — the existing node-addressing and bootdisk suites ARE
  # the direct-mode gate — and every wire rides fog's frozen verbs: the
  # plugin composes no PowerShell of its own (it owns no boot-order write
  # either; the post-node-mutation refresh is a READ that pulls the node's
  # truth into SCVMM's model).
  module ScvmmBootdisk
    # The fabric names no identity for the owning node. The SCVMM server
    # answers no cluster network-interface read to fall back on, so the
    # dial refuses rather than guesses; the override map is the operator's
    # escape hatch.
    SCVMM_NODE_UNADDRESSED_REFUSAL =
      N_('Refusing to address cluster node %<node>s: the SCVMM fabric names ' \
         'no host for it (no FQDN, no computer name), and the SCVMM server ' \
         'answers no cluster network-interface read to fall back on. A ' \
         'hyperv_node_overrides entry naming the node carries the data ' \
         'plane there. No node operation was attempted.')

    SCVMM_HOSTING_ROOT_REFUSAL =
      N_('%<step>s: the machine reports no usable storage root: its path ' \
         '%<path>s sits under no drive-rooted directory, so the boot disk ' \
         'has no provable home beside its config. Nothing was %<phase>s.')

    SCVMM_ATTACH_SYNC_REFUSAL =
      N_('The boot disk attached, but the SCVMM control plane could not ' \
         're-read the machine to sync its model (%<error>s): SCVMM may ' \
         'still read the machine as having no media. The build retries ' \
         'rather than ride on a drifted model.')

    # The create is async — fog answers immediately and the machine
    # materializes when the create job lands — so the pull waits for the job
    # wait's finish marker instead of polling the machine itself. The
    # wait's bound is the job wait's own ceiling plus the finish phase's
    # slack; the loop's deadline rides a MONOTONIC clock.
    SCVMM_FINISH_WAIT_SLACK = 300
    SCVMM_RIDE_POLL_INTERVAL = 5

    SCVMM_FINISH_FAILED_REFUSAL =
      N_('The boot disk ride aborted: the SCVMM create it waits on ended ' \
         'without a finished machine (%<error>s). The build retries rather ' \
         'than attach to a machine the control plane never completed.')

    SCVMM_BOOTDISK_SETTLE_REFUSAL =
      N_('The boot disk ride waited for the SCVMM create to finish, but the machine ' \
         'did not reach a usable state within %<ceiling>s. The create job may ' \
         'still be running or may have failed; its outcome is for the operator ' \
         'to check. Nothing was attached or changed.')

    # The machine's raw status decides — the states the control plane
    # reports for a machine that never materialized or is gone fail the ride at
    # once, naming the status, instead of riding the settle ceiling.
    SCVMM_UNUSABLE_MACHINE_STATUSES = %w[creationfailed missing unsupported].freeze

    SCVMM_MACHINE_STATUS_REFUSAL =
      N_('The boot disk ride refused the machine: the SCVMM server reports the machine %<vm_id>s ' \
         'status as %<status>s — a machine in that state cannot carry a build. Nothing was ' \
         'attached or changed.')

    # The dispatch refusal: the SCVMM handoff has no inline fallback —
    # the machine may not have materialized — so a task that cannot start
    # refuses naming the retry.
    BOOTDISK_HANDOFF_REFUSAL =
      N_('The boot disk transfer task could not start; the staged image was ' \
         'discarded and nothing was asked of the Hyper-V host. Retry the build ' \
         '— the transfer runs as its own task.')

    # The SCVMM ride gate: the finish marker gates the pull — it never
    # races the job wait — and the machine's own state read decides power. A
    # marker that says failed aborts at once with the job's own detail.
    def bootdisk_ride_check!(vm_id)
      return super unless scvmm_management?

      scvmm_wait_finish_ready(vm_id)
      server = scvmm_bootdisk_probe_machine(vm_id)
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

    # The pull's resolution arm: the request that staged the bytes never
    # resolved the machine's world — the pull does, after the marker says the
    # machine is finished: the ride gate, the alias for the reconciled
    # identity, and the placement the staged bytes land on.
    def scvmm_bootdisk_resolve_ticket(ticket)
      scvmm_id = ticket[:scvmm_id].presence || ticket[:vm_id]
      server = bootdisk_ride_check!(scvmm_id)
      write_bootdisk_alias(server.id, scvmm_id)
      roots = storage_roots
      root = if ticket[:storage_id].blank?
               bootdisk_placement_root!(server, 'bootdisk_pull', 'transferred', roots)
             else
               bootdisk_storage_root!(ticket[:storage_id], 'bootdisk_pull', 'transferred', roots)
             end
      ticket.merge!(target: bootdisk_host_path(root, ticket[:iso_filename].to_s),
                    root: root, node: reading_node(server))
    end

    # The SCVMM handoff: stage the image, freeze the claim under the
    # machine's create-time identity, and dispatch the pull — the HTTP request
    # never waits for the machine to materialize. The placement resolves in
    # the pull, where the machine exists.
    def scvmm_iso_handoff(isofile, vm_id, storage_id)
      ForemanHyperv::BootdiskTransfer.ensure_roots!
      staged = ForemanHyperv::BootdiskTransfer.stage(isofile, machine: vm_id)
      handed_off = false
      begin
        Rails.cache.delete(bootdisk_power_key(vm_id))
        Rails.cache.delete(bootdisk_task_key(vm_id))
        key = bootdisk_ticket_key(vm_id)
        Rails.cache.write(key, bootdisk_scvmm_ticket_payload(isofile, vm_id, staged, storage_id),
                          expires_in: BootdiskTickets::BOOTDISK_TICKET_TTL)
        task = dispatch_bootdisk_task(key)
        raise ForemanHyperv::OperationRefused, format(_(BOOTDISK_HANDOFF_REFUSAL)) unless task

        remember_bootdisk_task(vm_id, task)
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

    # The marker wait: poll the job wait's finish marker until it reads
    # ready; 'failed' aborts at once with the job's own detail. The bound is
    # the job wait's ceiling plus the finish phase's slack.
    def scvmm_wait_finish_ready(scvmm_id)
      ceiling = effective_scvmm_job_timeout + SCVMM_FINISH_WAIT_SLACK
      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + ceiling
      loop do
        marker = scvmm_finish_read_ready(scvmm_id)
        if marker.is_a?(Hash) && marker['state'] == 'ready'
          return marker
        elsif marker.is_a?(Hash) && marker['state'] == 'failed'
          raise ForemanHyperv::OperationRefused.new(SCVMM_FINISH_FAILED_REFUSAL,
                                                    error: sanitize_text(marker['error'].to_s))
        end

        if Process.clock_gettime(Process::CLOCK_MONOTONIC) >= deadline
          raise ForemanHyperv::OperationRefused.new(SCVMM_BOOTDISK_SETTLE_REFUSAL, ceiling: ceiling)
        end

        sleep SCVMM_RIDE_POLL_INTERVAL
      end
    end

    # The form's choices with the CSV's own sizings: each derived root pairs
    # with the CSV row that names it (the first wins a collision), so the
    # dropdown shows the free space the fabric answers. Dropped CSVs — the
    # ones naming no root — stay out, the derivation storage_roots rides.
    # A failed fabric read answers no choices (the log names the class):
    # the dropdown degrades the way storage_roots degrades, never a 500.
    # Public like its base: the form calls it.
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

    # One probe of the wait: a read that cannot answer — the machine not there
    # yet, or a transient fabric error — is "not settled yet", never a failed ride.
    def scvmm_bootdisk_probe_machine(vm_id)
      bootdisk_find_machine(vm_id)
    rescue StandardError => e
      logger.warn "Hyperv #{name}: the SCVMM bootdisk wait could not read the machine (#{e.class}); keeps waiting"
      nil
    end

    # The node-addressing arm (master-plan finding 6): the operator override
    # map first — the same parsing direct mode rides — then the owning
    # node's identity the fabric reports. Scheme/port inherit from the CR
    # url unless the override names a port, and the TLS refusal ladder
    # rides unchanged through the shared composition.
    def node_endpoint(node_name)
      return super unless scvmm_management?

      override = node_override(node_name)
      if override
        # The same destructuring direct mode rides: a bare host names no
        # port, and the CR's port stands in.
        override_host, override_port = override.split(':', 2)
        return compose_node_endpoint(override_host, override_port)
      end

      identity_host, identity_port = scvmm_node_identity(node_name)
      compose_node_endpoint(identity_host, identity_port)
    end

    # The data plane rides the OWNING NODE's direct client: client_for_node
    # composes it at the fabric-reported identity, and the SCVMM options
    # stay on the primary client only (the D1 posture — the data plane
    # never changes shape).
    def bootdisk_node_client(server)
      return super unless scvmm_management?

      client_for_node(reading_node(server))
    end

    # The storage-roots arm (D-P5-1): the canonical CSV mount roots derived
    # from the cached fabric — 0 extra shells, the cache is the source. A
    # failed fabric read warns and answers []: a root that cannot be read
    # is not a root, and attribution fails closed downstream.
    def storage_roots
      return super unless scvmm_management?

      scvmm_storage_roots
    end

    # The blank-storage-id placement arm (D-P5-1): the machine's own
    # SCVMM-reported Location parent — SCVMM vouches for where the machine
    # lives, and the ISO lands beside its config, the direct-mode placement
    # semantics.
    def bootdisk_placement_root!(server, step, phase, _roots)
      return super unless scvmm_management?

      scvmm_hosting_root!(server, step, phase)
    end

    # After the attach the control plane re-reads the machine: SCVMM never
    # drifts silently. MANDATORY — a failed refresh re-raises naming the
    # step; the media is mounted, the claim releases through the caller's
    # ensure, and the build retries.
    def attach_bootdisk_iso(disk_name, vm_id, storage_id:)
      server = super
      return server unless scvmm_management?

      scvmm_refresh_after_attach(vm_id)
      server
    end

    # After the eject the control plane re-reads the machine — BEST-EFFORT:
    # a failed refresh warns and never raises. The answer to the caller
    # stays true whatever the sync says; /unattended/built never blocks on
    # a refresh. The no-media path never reaches the eject, so it pays no
    # sync shell.
    def eject_loaded_drive(node_client, node, vm_id, drive)
      super
      return unless scvmm_management?

      scvmm_refresh_after_eject(vm_id)
    end

    # The fabric's hosts section answers the owning node's identity: its
    # FQDN, or — when the row names no FQDN — the computer name SCVMM
    # reports for it. Both are Get-SCVMHost facts; a row that names neither
    # is not an identity, and the refusal names the override hatch.
    def scvmm_node_identity(node_name)
      asked = node_name.to_s.strip.downcase
      host = scvmm_hosts.find { |row| scvmm_host_row_names?(row, asked) }
      return [host[:fqdn].to_s.strip, nil] if host && host[:fqdn].to_s.strip.present?
      return [host[:computer_name].to_s.strip, nil] if host && host[:computer_name].to_s.strip.present?

      raise ForemanHyperv::OperationRefused.new(SCVMM_NODE_UNADDRESSED_REFUSAL,
                                                node: sanitize_text(node_name))
    end

    # Case-insensitive, with the direct-mode short-name step: an IPv4
    # answer has no first label to skip to, and "192" must never answer
    # for it.
    def scvmm_host_row_names?(row, asked)
      return false if asked.empty?

      %i[computer_name name fqdn].any? { |key| scvmm_host_label_matches?(row[key], asked) }
    end

    def scvmm_host_label_matches?(value, asked)
      value = value.to_s.strip.downcase
      return false if value.empty?
      return value == asked if plain_ipv4?(value) || plain_ipv4?(asked)

      value == asked || value.split('.').first == asked.split('.').first
    end

    # Every CSV the fabric names, in the shape it answers (D-P5-1): the
    # SharedVolumes arm proves FULL PATHS on the measured fabric
    # (C:\ClusterStorage\Volume1/2/3) — a drive-rooted name rides as the
    # root; a bare name keeps the canonical-form construction (the
    # platform's own convention for a CSV mount). This is the swap the
    # canonical-form comment anticipated (ADR 0003 §7 decision 16).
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

    # A CSV name that names no root drops — and WARNS, naming itself with
    # the reason: the silent drop was the trap (evidence 37 §7b — the
    # path-shaped names dropped here answered roots=[] all the way to the
    # attach). The guards stay: an empty name or a traversal segment names
    # no root; so does a shape the gate cannot carry (a UNC share, a
    # drive-relative spelling) — dropped, never guessed.
    def scvmm_csv_root(csv)
      csv_name = csv[:name].to_s.strip
      return scvmm_dropped_csv_root(csv_name, 'empty') if csv_name.empty? || csv_name == '.'
      return scvmm_dropped_csv_root(csv_name, 'traversal') if csv_name.include?('..')

      if csv_name.match?(/\A[A-Za-z]:\\/)
        csv_name
      elsif csv_name.match?(/\A[A-Za-z0-9._\- ]+\z/)
        "C:\\ClusterStorage\\#{csv_name}"
      else
        scvmm_dropped_csv_root(csv_name, 'shape')
      end
    end

    # The drop's self-naming — an operator-facing log line, not localized
    # (the section decode's own idiom): the name + the reason, every time.
    def scvmm_dropped_csv_root(csv_name, reason)
      logger.warn "Hyperv #{name}: the SCVMM fabric named a CSV root the gate dropped (#{reason}): " \
                  "#{csv_name.inspect} — it names no storage root"
      nil
    end

    # The drive-rooted shape gate: a Location without one is not a storage
    # root, and the refusal lands before any staging.
    def scvmm_hosting_root!(server, step, phase)
      path = normalize_windows_path(server.path.to_s)
      parent = path.split('\\')[0..-2].to_a.join('\\')
      return parent if parent.match?(/\A[A-Za-z]:\\/)

      raise ArgumentError, format(_(SCVMM_HOSTING_ROOT_REFUSAL),
                                  step: step, path: server.path.inspect, phase: phase)
    end

    def scvmm_refresh_after_attach(vm_id)
      client.refresh_scvmm_vm(id: vm_id)
    rescue StandardError => e
      raise ForemanHyperv::OperationRefused, format(_(SCVMM_ATTACH_SYNC_REFUSAL), error: e.class)
    end

    def scvmm_refresh_after_eject(vm_id)
      client.refresh_scvmm_vm(id: vm_id)
    rescue StandardError => e
      logger.warn "Hyperv #{name}: the SCVMM control plane could not re-read #{vm_id} after the " \
                  "boot disk eject (#{e.class}); SCVMM's model may lag the node until it can"
    end
  end
end
