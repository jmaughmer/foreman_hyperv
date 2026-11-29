# frozen_string_literal: true

# hygiene: size-exempt

module ForemanHyperv
  # What the cluster's own roles say about a machine, and what may be changed.
  # A clustered machine is two objects: the VM on its node, and a cluster ROLE
  # deciding which nodes own it and whether the cluster moves it. Fog's write
  # is indeterminate once sent (measured: a successful Add answers with a body
  # its decoder refuses), so nothing here trusts a write's return — the proof
  # is a post-write read of the role keyed on the machine's id. The index built
  # here is also what ClusterRegistration joins against. Included into Hyperv.
  module ClusterRoles
    # A node-identity name is quoted into the remote guard script only in this
    # shape — a host or node name, nothing a shell reads as special. A name
    # outside it is refused before anything is sent: the guard is a server-side
    # check, not a string exercise.
    NODE_NAME_SHAPE = /\A[A-Za-z0-9][A-Za-z0-9.-]{0,252}\z/

    # $env:COMPUTERNAME answers with the NETBIOS name: up to 15 characters,
    # uppercase. Cluster lists and overrides carry the full name, so the guard
    # accepts the full name AND its 15-character truncation, for the node's own
    # name and the first label of the identity host. PowerShell's -in comparison
    # is case-insensitive, so no Ruby-side case folding rides the wire.
    NETBIOS_MAX_LENGTH = 15

    # A fog write over WinRM is INDETERMINATE once sent (measured: a successful
    # Add-ClusterVirtualMachineRole raising Fog::JSON::DecodeError on the empty
    # reply), so the only proof is a post-write read of the role keyed on the
    # machine's id — any node's cluster service replies for the whole cluster.
    # Absent after these attempts is indeterminate; indeterminate means touch
    # nothing. This is the wait between attempts.
    ROLE_READBACK_ATTEMPTS = 3
    ROLE_READBACK_INTERVAL = 30

    # Both templates take their values as Foreman::Exception params, sprinted
    # once at render: a percent sign in a value can never break the render, and
    # every value passes through strand_param. The class name is bare words; the
    # first line is fog's own text, carried sanitized, with `readback-empty`
    # where the write itself did not raise.
    ROLE_STRAND_FAILURE =
      N_('Placing the virtual machine %<uuid>s in the cluster did not provably succeed ' \
         '(the request reached the cluster, its outcome is unknown): %<error_class>s — ' \
         '%<first_line>s. The machine at %<path>s named %<name>s has been left exactly as ' \
         'it is: nothing was stopped, deleted or un-clustered, because tearing down a ' \
         'machine the cluster may already own destroys the wrong thing. The strand is ' \
         'in the log for an operator to resolve by hand.')

    ROLE_STRAND_EMPTY =
      N_('Placing the virtual machine %<uuid>s in the cluster did not provably succeed ' \
         '(the request reached the cluster, its outcome is unknown): readback-empty. ' \
         'The machine at %<path>s named %<name>s has been left exactly as it is: nothing ' \
         'was stopped, deleted or un-clustered, because tearing down a machine the ' \
         'cluster may already own destroys the wrong thing. The strand is in the log ' \
         'for an operator to resolve by hand.')

    # Hyper-V names a role after the machine; the prefix is the readback
    # fallback when the role's VM-id property is not populated.
    ROLE_NAME_PREFIX = 'Virtual Machine '

    # How many live reads the role index demands before it believes a
    # flap-shaped answer: two asks a pause apart. The WinRM flaps on record
    # cleared within seconds, and the cap keeps a true outage at one pause with
    # the same honest answer it gives today.
    ROLE_INDEX_PROBE_ATTEMPTS = 2
    ROLE_INDEX_READ_ATTEMPTS = 2

    private

    # The cluster's roles keyed by BOTH identities that name a machine: the
    # reported machine id (case-insensitively) and the group name the cluster
    # builds from the machine's name, because the id field is undocumented and
    # can come back empty. One read answers the page; a per-machine probe would
    # multiply a 2–8 s round trip. :not_a_cluster, :unsupported and nil license
    # different operator actions; only the empty index answers "no role".
    def cluster_role_index
      return @cluster_role_index if instance_variable_defined?(:@cluster_role_index)

      @cluster_role_index = build_cluster_role_index
    end

    # The verdicts come from LIVE reads and fog's Real#supports_clusters?
    # rescues every transport error into false — one flap used to memoize
    # "Stand-alone" for a clustered machine (observed live). A flap answers
    # differently one pause later; a genuine stand-alone host does not.
    def build_cluster_role_index
      # A listing in flight started this read when its probe answered CLUSTER;
      # that YES needs no flapped-NO confirmation, so the lane's array — even an
      # empty one — builds the index with ZERO reads on the resource's client. No
      # lane runs the sequential path below verbatim, retry and all.
      lane = take_pipelined_role_read
      return index_cluster_roles(lane) if lane

      return :not_a_cluster unless cluster_membership_confirmed?

      index_cluster_roles(read_cluster_roles)
    rescue StandardError => e
      # "Could not answer" stays its own answer — see vm_registration. A probe
      # that RAISES rides here too; it is not the flap the retry speaks of.
      logger.warn "The instance list could not read cluster roles for #{name}: " \
                  "#{e.class}: #{e.message.to_s.lines.first.to_s.strip}"
      nil
    end

    # The lane's roles, or nil for "no lane" (never started, or already
    # claimed). A lane that FAILED is named once with its own words, then
    # answers nil so the sequential path — and its retry — still runs.
    def take_pipelined_role_read
      return nil unless instance_variable_defined?(:@listing_pipeline) && @listing_pipeline

      @listing_pipeline.take_role_lane
    rescue StandardError => e
      logger.warn "The pipelined cluster role read for #{name} failed " \
                  "(#{e.class}: #{e.message.to_s.lines.first.to_s.strip}); reading cluster roles synchronously"
      nil
    end

    # The lane's read body: the roles listing on the pipeline's
    # OWN fresh client — the one-client-one-thread WinRM rule the whole
    # pipeline holds — normalized exactly like the sequential read so both
    # paths hand index_cluster_roles the same shape.
    def pipelined_role_read(roles_client)
      Array(roles_client.cluster_virtual_machine_roles.all).flatten.compact
    end

    # Roles keyed by BOTH identities that name a machine — the shared body of
    # the lane and sequential indexes, so the two paths cannot drift.
    def index_cluster_roles(roles)
      roles.each_with_object({}) do |role, index|
        role_id = role.respond_to?(:virtual_machine_id) ? role.virtual_machine_id : nil
        index[role_id.to_s.downcase] = role if role_id.present?
        role_name = role.respond_to?(:name) ? role.name.to_s : ''
        index[role_name] = role if role_name.start_with?(ROLE_NAME_PREFIX)
      end
    end

    # A false from the membership probe is confirmed by ONE more probe a
    # pause later. Two consistent answers ARE the verdict — no third
    # attempt, so a stand-alone deployment pays one confirmation and never
    # a spin, and a flapped no followed by a yes never reaches the page.
    def cluster_membership_confirmed?
      (1..ROLE_INDEX_PROBE_ATTEMPTS).each do |attempt|
        return true if client.supports_clusters?

        flap_pause if attempt < ROLE_INDEX_PROBE_ATTEMPTS
      end
      false
    end

    # The roles listing retried once on a raise — the same flap, the same
    # pause. A read that raises through the retry re-raises the original
    # error into the outer rescue: the page answers:unknown exactly as it
    # does today, one pause later.
    def read_cluster_roles
      (1..ROLE_INDEX_READ_ATTEMPTS).each do |attempt|
        return Array(client.cluster_virtual_machine_roles.all).flatten.compact
      rescue StandardError
        raise if attempt >= ROLE_INDEX_READ_ATTEMPTS

        flap_pause
      end
    end

    # The pause between retry attempts, on its own method so tests pin the CALLS
    # without running the clock. Two seconds is a rounding error against the 2–8
    # s a healthy cluster read costs. The role index, the gate's re-ask and the
    # listing retry wait out the SAME transport flap; one flap, one pause.
    def flap_pause
      sleep Hyperv::FLAP_RETRY_DELAY_SECONDS
    end

    # Put the machine into the cluster and PROVE it: the write is indeterminate
    # once sent, so its silence is not success and its exception is not failure.
    # Only finding the role by the machine's id in a readback on this resource's
    # own endpoint answers yes. Anything else is indeterminate: the strand
    # record goes to the log and StrandIndeterminate stops the caller from
    # tearing anything down. A fog too old to add roles raises before sending.
    def add_cluster_role_proven(vm, service: client, target: vm.computer_name)
      unless service.respond_to?(:add_cluster_virtual_machine_role)
        raise Foreman::Exception,
              _('Placing a virtual machine in a cluster needs a fog-hyperv that can add cluster roles')
      end

      send_error = nil
      begin
        # Everything from here on is post-send: after this line every exception
        # class — including fog's decode error on a success — is indeterminate
        # and belongs to the readback, not to a rollback.
        service.add_cluster_virtual_machine_role(id: vm.id, computer_name: target)
      rescue StandardError => e
        send_error = e
      end

      ROLE_READBACK_ATTEMPTS.times do |attempt|
        if attempt.positive?
          # The per-attempt cap is the WinRM operation timeout; this is the gap
          # between attempts, so a slow-but-committing Add is still caught.
          sleep ROLE_READBACK_INTERVAL
        end

        found, readback_error = readback_finds_role?(vm)
        return true if found

        # Keep the first readback failure: with no send error it is the one the
        # strand record quotes; with a send error the send tells the story.
        send_error ||= readback_error
      end

      record_role_strand(vm, send_error)
      # The params go to the constructor; as raise's third argument Ruby would
      # read them as a backtrace.
      raise StrandIndeterminate.new(strand_message_template(send_error), strand_message_params(vm, send_error))
    end

    # One pass of the proof. A role counts as found when it carries the
    # machine's id (case-insensitively, like fog's -VMId filter), or when the
    # undocumented id property is empty and the role's documented name is this
    # machine's. Anything else is not this machine's role.
    def readback_finds_role?(vm)
      roles = Array(client.cluster_virtual_machine_roles.all(vm_id: vm.id)).flatten.compact
      wanted_role_name = "#{ROLE_NAME_PREFIX}#{vm.name}"
      found = roles.any? do |role|
        role_id = role.respond_to?(:virtual_machine_id) ? role.virtual_machine_id : nil
        if role_id.presence
          role_id.to_s.casecmp(vm.id.to_s).zero?
        else
          role.name.to_s.casecmp(wanted_role_name).zero?
        end
      end
      [found, nil]
    rescue StandardError => e
      # A readback that cannot answer is not an absent readback: the attempt
      # counts, but the strand record quotes this as its reason.
      [false, e]
    end

    # The strand record: what was asked for, where the machine was left, and
    # why the plugin will not guess — in the log, for the operator who has to
    # reconcile it by hand. The StrandIndeterminate raise that follows is the
    # refusal itself; this is the record of what the refusal is about.
    def record_role_strand(vm, error)
      logger.warn format(
        'Hyper-V cluster role strand: virtual machine %<uuid>s (name %<name>s) at %<path>s was asked ' \
        'to join the cluster and the outcome is unproven (%<reason>s). Left untouched: machine, disks, ' \
        'role. An operator must reconcile it by hand.',
        uuid: strand_param(vm&.id), name: strand_param(vm&.name), path: strand_param(vm&.path),
        reason: strand_reason(error)
      )
    end

    # Either the send's own first line, or the fact that no readback ever
    # answered. Both go through the sanitizer, so neither can carry a percent
    # sign or a control character into the log line.
    def strand_reason(error)
      return 'readback-empty' unless error

      "#{strand_param(error.class.name)}: #{sanitize_text(error.message.to_s.lines.first)}"
    end

    # The template and params go to Foreman::Exception, which sprintfs once at
    # render — the values never become part of the template.
    def strand_message_template(error)
      error ? ROLE_STRAND_FAILURE : ROLE_STRAND_EMPTY
    end

    def strand_message_params(vm, error)
      base = {
        uuid: strand_param(vm&.id),
        path: strand_param(vm&.path),
        name: strand_param(vm&.name)
      }
      if error
        base[:error_class] = strand_param(error.class.name)
        base[:first_line] = sanitize_text(error.message.to_s.lines.first)
      end
      base
    end

    # Identifiers the plugin itself holds (a GUID, a fog-reported path, a
    # validated name) kept safe for a sprintf target: no percent sign, no
    # control characters, bounded length.
    def strand_param(value)
      value.to_s.gsub(/[^[:print:]]/, '').delete('%').truncate(200)
    end

    # fog's own text, made safe the same way. Kept to one line and 200
    # characters: this is a quotation for operators, not a transcript.
    def sanitize_text(text)
      text.to_s.gsub(/[^[:print:]]/, '').delete('%').truncate(200)
    end

    # Takes the clustered role off a machine, leaving the machine alone. A role
    # the cluster will not give up stops the teardown: deleting a machine whose
    # role still points at its files leaves the cluster holding a claim on
    # storage that no longer describes anything. When the enablement stands, the
    # removal rides a two-element cmdlist whose FIRST element is the
    # node-identity guard (every connection shell is its own shell, measured);
    # fog's own removal script rides second, its measured readback the proof.
    def remove_cluster_role(vm)
      node = ((vm.respond_to?(:owner_node) && vm.owner_node.presence) || vm.computer_name).to_s.strip
      service = vm.service || client

      # Validated before composing anything: an id that is not an id is the
      # user's bad input, not a cluster that refused.
      ForemanHyperv::InputValidation.validate_id!(vm.id)
      # Composed before any rescue can fold it: a name that cannot be quoted
      # into the guard is refused as itself, not as a cluster that "would not
      # release the role" — it never reached the cluster.
      guard = guarded_role_guard(node)

      begin
        script = Fog::Hyperv::Utils::ClusterRole.build_removal_script(vm.id)
        out = service.run_cmdlist([[guard, {}], [script, {}]], target_computer: node, skip_json: true)
        unless out.stdout.to_s.strip.empty?
          logger.warn 'The clustered role removal answered with a result body; it emits none'
          raise Foreman::Exception,
                _('Refusing to delete a clustered virtual machine while its role removal did not answer cleanly')
        end
      rescue StandardError => e
        # A fog failure's text can carry the remote command line, and
        # Foreman::Exception sprintfs again at render: class quoted, text not.
        logger.warn "The Hyper-V cluster would not release the role: #{e.class}"
        raise Foreman::Exception,
              _('Refusing to delete a clustered virtual machine while the cluster still holds its role')
      end
    end

    # The guard script, or nil when this fog build composes none. The
    # candidates are the node's own name and the first label of the identity
    # that reaches it — each with its 15-character NETBIOS truncation, because
    # $env:COMPUTERNAME caps there while cluster reads carry the full name.
    # PowerShell's -notin is case-insensitive.
    def guarded_role_guard(node)
      identity = node_override(node).to_s.split(':', 2).first.to_s
      candidates = [node, identity.split('.').first].reject { |c| c.to_s.empty? }
      candidates.each do |candidate|
        unless candidate.match?(NODE_NAME_SHAPE)
          raise ForemanHyperv::OperationRefused,
                _('Refusing to remove a cluster role while the target node name is not a name this ' \
                  'plugin can put through its identity guard; nothing was asked of the host with that name')
        end
      end
      terms = candidates.flat_map { |c| [c, c[0, NETBIOS_MAX_LENGTH]] }.map(&:downcase).uniq
      quoted = terms.map { |term| "'#{term.gsub("'", "''")}'" }.join(', ')
      %(if ($env:COMPUTERNAME -notin @(#{quoted})) { throw "foreman_hyperv node identity mismatch: $env:COMPUTERNAME" })
    end

    # The machine as the node that owns it right now sees it, or nil when no
    # cluster role claims it. The node asked is addressed by an IDENTITY that
    # resolves — the override host, the endpoint host for the endpoint's own
    # node, or the cluster's client-role address — never the unqualified name
    # (measured); a node with no usable identity is refused its reads by name.
    def vm_from_cluster_owner(uuid)
      # Checked before the StandardError rescue below can fold it into nil: a
      # hostile id must raise, not answer "no owner", and this read takes the
      # id to fog, so GUID-only here as well (find_vm_by_uuid already refuses
      # it; this is the same gate at the second door).
      ForemanHyperv::InputValidation.validate_id!(uuid)
      return nil unless client.respond_to?(:cluster_virtual_machine_roles) &&
                        client.respond_to?(:supports_clusters?) && client.supports_clusters?

      role = [client.cluster_virtual_machine_roles.all(vm_id: uuid)].flatten.compact.first
      return nil unless role&.owner_node

      owner = role.owner_node.to_s.strip
      override = node_override(owner)
      drop_hypervisor_list_unless_named(owner)
      if override
        identity_host = override.split(':', 2).first
        logger.info "Virtual machine #{uuid} is owned by cluster node #{owner}, reading it from its override endpoint"
        return client_for_node(owner).servers.get(uuid, computer_name: identity_host)
      end

      if endpoint_serves_node?(owner)
        logger.info "Virtual machine #{uuid} is owned by this endpoint's own node, reading it here"
        return client.servers.get(uuid, computer_name: endpoint_host_name)
      end

      # rung 3: the cluster itself names the node's address. A node the read
      # cannot answer for raises naming itself — fog would take the unqualified
      # name to its completion sink, which can complete against the WRONG endpoint
      # and fake a pass, so the name never leaves here without an address.
      address = discover_node_address(owner)
      logger.info "Virtual machine #{uuid} is owned by cluster node #{owner}, reading it at the cluster's address"
      client_for_node(owner).servers.get(uuid, computer_name: address)
    rescue StandardError => e
      raise if e.is_a?(ForemanHyperv::UnsafeIdentifier)

      # A refusal to compose is a decision, not an unreadable wire: it
      # travels up as itself instead of being folded into the nil that says
      # "no owner answered" — the same rule cluster_membership_state applies
      # to the ledger's own refusal.
      raise if e.is_a?(ForemanHyperv::OperationRefused)

      logger.warn "Clustered lookup of virtual machine #{uuid} failed: #{e.message.lines.first}"
      nil
    end
  end
end
