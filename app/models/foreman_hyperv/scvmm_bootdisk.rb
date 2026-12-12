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

    # The create is async — fog answers immediately and the machine materializes
    # when the create job lands — so the ISO step can meet a machine not there yet
    # or still UnderCreation. The wait is bounded by the measured create-job span.
    SCVMM_BOOTDISK_RIDE_WAIT_CEILING = 600

    SCVMM_BOOTDISK_SETTLE_REFUSAL =
      N_('The boot disk ride waited for the machine to settle after its SCVMM ' \
         'create, but it did not reach a powered-off state within %<ceiling>s. ' \
         'The create job may still be running or may have failed; its outcome is ' \
         'for the operator to check. Nothing was attached or changed.')

    # The SCVMM ride gate: poll until the machine reports Off, refuse one already
    # powered, and answer an honest refusal if the create never settles. Direct
    # mode answers super untouched.
    def bootdisk_ride_check!(vm_id)
      return super unless scvmm_management?

      deadline = Time.now.utc + SCVMM_BOOTDISK_RIDE_WAIT_CEILING
      loop do
        server = scvmm_bootdisk_probe_machine(vm_id)
        return server if server&.state == :Off
        if server&.state
          raise ForemanHyperv::OperationRefused.new(BootdiskProvisioning::BOOTDISK_POWER_REFUSAL,
                                                    state: sanitize_text(server.state.inspect))
        end
        break if Time.now.utc >= deadline

        sleep ScvmmLifecycle::SCVMM_JOB_POLL_INTERVAL
      end
      raise ForemanHyperv::OperationRefused.new(SCVMM_BOOTDISK_SETTLE_REFUSAL,
                                                ceiling: SCVMM_BOOTDISK_RIDE_WAIT_CEILING)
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
