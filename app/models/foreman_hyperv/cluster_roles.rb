# frozen_string_literal: true

# hygiene: size-exempt

module ForemanHyperv
  # What the cluster's own roles say about a machine, and what may be changed.
  #
  # A clustered Hyper-V machine is two objects: the VM on its node, and a cluster
  # ROLE that decides which nodes own it and whether the cluster moves it. Fog
  # writes roles over WinRM, and a WinRM write is indeterminate the moment the
  # request has been sent — the measured shape is a successful
  # Add-ClusterVirtualMachineRole answering with a body its decoder refuses.
  # So nothing here trusts a write's return: the proof is a post-write read of
  # the role keyed on the machine's id, and an answer that never arrived is
  # reported as a strand for an operator to resolve by hand rather than answered
  # by tearing down a machine the cluster may already own.
  #
  # The one index built here is also what the page-facing concern,
  # ClusterRegistration, joins against: keyed twice, on the role's id property
  # when it is populated and on the documented role-name fallback when it is
  # not, so a listing pays one cluster round trip rather than one per machine.
  #
  # Included into ForemanHyperv::Hyperv. The public methods here are the ones the
  # controllers call; the rest stay private on the model, reading the client,
  # the cache and the log through it.
  module ClusterRoles

    # A node-identity name is quoted into the remote guard script
    # only in this shape — a host or node name, nothing a shell or PowerShell
    # reads as special. A name outside it is refused before anything is sent:
    # the guard is a server-side check, not a string exercise, and a name that
    # cannot be quoted safely is not a name to dial.
    NODE_NAME_SHAPE = /\A[A-Za-z0-9][A-Za-z0-9.-]{0,252}\z/

    # What $env:COMPUTERNAME answers with is the NETBIOS computer name: up to 15
    # characters, uppercase. Cluster node lists and operator overrides carry the
    # full (possibly DNS, possibly longer) name, so the guard accepts the full
    # name AND its 15-character truncation, for the node's own name and for the
    # first label of the identity host. PowerShell's -in comparison is
    # case-insensitive, so no Ruby-side case folding rides the wire.
    NETBIOS_MAX_LENGTH = 15

    # A fog write over WinRM is INDETERMINATE once the request has been
    # sent — the measured behaviour at the pinned fog is a successful
    # Add-ClusterVirtualMachineRole raising Fog::JSON::DecodeError on the empty
    # reply — so the only proof of success is a post-write read of the role,
    # keyed on the machine's id, taken as a cluster read on the compute
    # resource's own endpoint (an answer from any node was measured: the cluster
    # service replies for the whole cluster). Absent, empty or partial after
    # these attempts is indeterminate, and indeterminate means touch nothing.
    # The per-attempt cap is the WinRM operation timeout; this is the wait
    # between attempts.
    ROLE_READBACK_ATTEMPTS = 3
    ROLE_READBACK_INTERVAL = 30

    # Both templates take their values as Foreman::Exception params, which the
    # class sprints exactly once when it renders: a value that carries a percent
    # sign can never break the render, and every value passes through
    # strand_param anyway. The class name is always bare words; the first line is
    # fog's own text and is carried sanitized, with `readback-empty` for the
    # case where the write itself did not raise.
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

    # Hyper-V names a machine's cluster role after the machine; the prefix is
    # what a readback falls back to when the role's VM-id property is not
    # populated (see add_cluster_role_proven).
    ROLE_NAME_PREFIX = 'Virtual Machine '

    # How many live reads the role index demands before it believes
    # a flap-shaped answer. Two asks a pause apart (the wait itself is the
    # shared FLAP_RETRY_DELAY_SECONDS below): the WinRM flaps on record
    # cleared within seconds (a fresh instance read correctly while the
    # memo still held the flap's answer), and the cap keeps a true outage
    # at one pause with the same honest answer it gives today.
    ROLE_INDEX_PROBE_ATTEMPTS = 2
    ROLE_INDEX_READ_ATTEMPTS = 2

    private

    # The cluster's roles keyed by BOTH identities that name a machine: its
    # reported machine id — case-insensitively, because the cluster reports ids
    # upper-case and the plugin holds them lower-case, and fog's own -VMId filter
    # matches case-insensitively too — and the group name the cluster builds from
    # the machine's name, because the id field is reported on ClusterGroup but
    # undocumented and can come back empty (the same acceptance readback_finds_role?
    # uses on the create path). One read answers the whole page; a per-machine
    # probe would multiply a 2–8 s round trip by the row count.
    #
    # Three ways this answers WITHOUT an index, kept distinct from each other and
    # from an empty index because they license different operator actions:
    #:not_a_cluster (the endpoint disproved the question — everything it holds
    # is stand-alone),:unsupported (a fog that cannot be asked), and nil (asked,
    # could not answer). Only the empty index is the answer "no role".
    def cluster_role_index
      return @cluster_role_index if instance_variable_defined?(:@cluster_role_index)

      @cluster_role_index = build_cluster_role_index
    end

    # The answers this builds its verdicts from are LIVE reads, and
    # fog's Real#supports_clusters? rescues every transport error into
    # false — so one WinRM flap used to write:not_a_cluster into this
    # instance's memo and the page printed "Stand-alone" for a clustered
    # machine (observed live; a fresh instance seconds later read
    # correctly). The retry below is the plugin's only lever: a flap
    # answers differently one pause later, a genuine stand-alone host does
    # not. The tri-state is untouched — a read that raises through the
    # retry is still nil, "could not answer".
    def build_cluster_role_index
    # A listing in flight started this read the moment its probe
    # answered CLUSTER. That YES is the membership answer — 's
    # confirmation exists for a flapped NO, and a flapped no never started
    # a lane — so the lane's array, even an empty one, builds the index
    # with ZERO reads on the resource's own client. No lane (no listing, a
    # stand-alone gate, a failed lane) runs the sequential path below
    # verbatim, retry and all.
      lane = take_pipelined_role_read
      return index_cluster_roles(lane) if lane

      return :not_a_cluster unless cluster_membership_confirmed?

      index_cluster_roles(read_cluster_roles)
    rescue StandardError => e
    # "Could not answer" stays its own answer — see vm_registration. A
    # probe that RAISES (a fog outside this fork's swallow-everything
    # contract) rides here too, and is not the flap the retry speaks of.
      logger.warn "The instance list could not read cluster roles for #{name}: " \
                  "#{e.class}: #{e.message.to_s.lines.first.to_s.strip}"
      nil
    end

    # The lane's roles, or nil for "no lane" (never started — the
    # common no-listing case — or already claimed). A lane that FAILED is
    # named once with its own words, then answers nil so the sequential path
    # runs: the operator sees the pipelined read failed, and the page still
    # gets the retry the sequential path has always had.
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

    # Roles keyed by BOTH identities that name a machine — the shared body
    # of the lane-delivered and the sequential index, so the two paths can
    # never drift (see cluster_role_index for why both keys exist).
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

    # The pause between retry attempts, on its own method so tests pin the
    # CALLS without running the clock. Two seconds is a rounding error
    # against the 2–8 s a healthy cluster read already costs, and well
    # inside the flaps on record. renamed this from
    # role_index_flap_pause: the role index, the cluster gate's re-ask and
    # the cluster listing retry all wait out the SAME transport flap, and
    # one flap deserves one pause.
    def flap_pause
      sleep Hyperv::FLAP_RETRY_DELAY_SECONDS
    end

    #. Put the machine into the cluster and PROVE it: fog writes over
    # WinRM are indeterminate once the request has been sent — measured at the
    # pinned fog, a successful Add raises Fog::JSON::DecodeError on its empty
    # reply — so the write's silence is not success and its exception is not
    # failure. Only finding the role by the machine's id in a readback answers
    # yes. The read is a cluster read on the compute resource's own endpoint
    # (any node's cluster service answers for the whole cluster — measured), not
    # a per-node call, so it needs no node targeting. Anything else — fog's
    # exception, a raising readback, or absent/partial roles after
    # ROLE_READBACK_ATTEMPTS tries — is indeterminate: the strand record goes to
    # the log, and StrandIndeterminate stops the caller from tearing anything
    # down. The fog call being absent (fog too old to add roles) still raises
    # BEFORE anything is sent, which keeps its deterministic rollback.
    # The Add rides the client that built the machine (default: this
    # resource's own client), dialled at an identity THAT client's host set
    # registers (default: the model's name, which is honest when the model is
    # self-rung). The proof is unchanged either way — the role readback stays
    # a cluster read on the resource's own endpoint, which every node of the
    # cluster answers for.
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
    # The params go to the constructor (Foreman::Exception#initialize takes
    # message plus params); passing them as raise's third argument would make
    # Ruby read them as a backtrace.
      raise StrandIndeterminate.new(strand_message_template(send_error), strand_message_params(vm, send_error))
    end

    # One pass of the proof. A role counts as found when it carries the
    # machine's id (case-insensitively: fog's own collection filters -VMId
    # case-insensitively too), or when the id property is empty — the field is
    # reported on ClusterGroup but not documented, so it may be missing on real
    # hosts — and the role's documented name is this machine's. Anything that
    # matches neither is not this machine's role: an absent answer here is a
    # clean "no", which is still not a proof either way.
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

    # The template and params are handed to Foreman::Exception, which sprintfs
    # them once at render time — the values never become part of the template,
    # so a percent sign in one of them cannot break the render.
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

    # Identifiers the plugin itself holds (a GUID from fog, a fog-reported path,
    # a validated name) kept safe for a sprintf target: no percent sign, no
    # control characters, bounded length.
    def strand_param(value)
      value.to_s.gsub(/[^[:print:]]/, '').delete('%').truncate(200)
    end

    # fog's own text, made safe the same way. Kept to one line and 200
    # characters: this is a quotation for operators, not a transcript.
    def sanitize_text(text)
      text.to_s.gsub(/[^[:print:]]/, '').delete('%').truncate(200)
    end

    # Takes the clustered role off a machine, leaving the machine itself alone. A
    # role the cluster will not give up stops the teardown rather than continuing
    # under it: deleting a machine whose role still points at its files leaves the
    # cluster holding a claim on storage that no longer describes anything, which is
    # worse to clean up than a machine that refused to delete.
    #
    # When the enablement stands, the
    # removal rides a two-element cmdlist whose FIRST element is the node-identity
    # guard — every connection shell is its own shell (measured), so a guard in a
    # separate read could answer for one machine and the mutation run on another.
    # The guard throws server-side when the machine dialled is not the node named,
    # and fog's own error detection carries that out as a refusal; the second
    # element is fog's own removal script, whose readback (the measured
    # ClusterObjectNotFound miss) is the proof the removal happened — the plugin
    # duplicates nothing of that contract, it only composes the guard in front.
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
    # A fog failure's own text can carry the remote command line, including
    # percent signs, and Foreman::Exception sprintfs its message again when
    # it renders: the class is quoted, the text is not.
        logger.warn "The Hyper-V cluster would not release the role: #{e.class}"
        raise Foreman::Exception,
              _('Refusing to delete a clustered virtual machine while the cluster still holds its role')
      end
    end

    # The guard script, or nil when this build/era does not compose one (the
    # pre-enablement fog paths). The candidates are the node's own name and the
    # first label of the identity that reaches it — each with its 15-character
    # truncation, because $env:COMPUTERNAME answers the NETBIOS name, which is
    # uppercase and capped at 15 while cluster reads and operator overrides
    # carry the full DNS-flavoured name (the pre-fix behaviour, pre-registered as
    # the >15-character red test: the guard must not false-refuse a long name
    # that is honestly the machine's own). PowerShell's -notin is
    # case-insensitive; no case folding rides the wire beyond these terms.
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

    # The machine as the node that owns it right now sees it, or nil when no cluster
    # role claims it — the whole point being the case where the endpoint no longer
    # answers for it. Every action on a machine starts with this lookup, so the
    # node this asks is addressed by an IDENTITY that resolves, never by the
    # role's unqualified name (measured): the override host when the operator
    # supplied one, the endpoint host when the owner is the endpoint's
    # own node, the address the cluster gives the node under the client-role
    # pick rule, and nothing else — a node with no usable identity is
    # refused its reads by name, and no fog call carries its unqualified name.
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

    # rung 3: the cluster itself names the node's address. A node
    # the read cannot answer for raises naming itself — fog would take the
    # unqualified name to its completion sink, the prefix-cache path that
    # can complete against the WRONG endpoint and fake a pass, so the
    # name never leaves here without an address behind it.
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
