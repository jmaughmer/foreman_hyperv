# frozen_string_literal: true

module ForemanHyperv
  # What the cluster's own roles say about a machine, and what may be changed.
  # A clustered machine is two objects: the VM on its node, and a cluster ROLE
  # deciding which nodes own it and whether the cluster moves it. Fog's write
  # is indeterminate once sent, so nothing here trusts a write's return — the
  # proof is a post-write read of the role keyed on the machine's id. Included
  # into Hyperv.
  module ClusterRoles
    include ForemanHyperv::FlapRetry

    # A node-identity name is passed to the cluster's removal guard only in
    # this shape; a name outside it is refused before anything is sent.
    NODE_NAME_SHAPE = /\A[A-Za-z0-9][A-Za-z0-9.-]{0,252}\z/

    # A cached cluster route names the endpoint identity that served a machine
    # last; owners move only through live migration or failover, and every
    # refused cached read re-routes through the role, so the TTL only bounds
    # how long an unmoved machine keeps a stale shortcut.
    CLUSTER_ROUTE_TTL = 4.hours

    # A fog write over WinRM is indeterminate once sent (a successful Add can
    # raise on decoding its own empty reply), so the only proof is a post-write
    # readback keyed on the machine's id. Unseen after the budget is spent is
    # indeterminate; indeterminate means touch nothing. The budget bounds the
    # whole proof-wait: the first read is immediate, later reads ride the poll
    # gap, and the last wait never overshoots the deadline — so the create's
    # request time stays inside the proxy's window however long the cluster
    # takes to show the role.
    ROLE_READBACK_BUDGET_SECONDS = 10
    ROLE_READBACK_POLL_SECONDS = 1

    # Both templates take their values as Foreman::Exception params, sprintfed
    # once at render; every value passes through sanitize_text. The first line
    # is fog's own text, carried sanitized, with `readback-empty` where the
    # write itself did not raise.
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

    # The cached cluster node that serves this machine, written by every read
    # the cluster routed and by every bootdisk attach on a clustered resource.
    # A shortcut only: ClusterRoutedMachine re-reads through the role the
    # moment the cached node refuses.
    def cluster_route_identity(uuid)
      Rails.cache.read(cluster_route_cache_key(uuid))
    end

    def cache_cluster_route(uuid, identity)
      return if id.blank? || uuid.blank? || identity.blank?

      # Stored in canonical (lower) case: the machine states its own name
      # however its OS spells it, while override maps, cache keys and client
      # memos all look up lower. The raw name still rides every live call.
      Rails.cache.write(cluster_route_cache_key(uuid), identity.to_s.downcase, expires_in: CLUSTER_ROUTE_TTL)
    end

    def drop_cluster_route(uuid)
      Rails.cache.delete(cluster_route_cache_key(uuid))
    end

    # A cached route, read now: the named node first, the cluster role once if
    # the route went stale — that role re-read is the door the lazy machine
    # comes back through, and it re-warms a new route. With no owner named, the
    # node's own error is the verdict. Both the eager finder and the lazy proxy
    # come through here.
    def read_routed_vm(uuid, node_name)
      read_vm_on_node(uuid, node_name)
    rescue Fog::Errors::NotFound, Fog::Hyperv::Errors::PSError, ForemanHyperv::OperationRefused => e
      drop_cluster_route(uuid)
      rerouted = vm_from_cluster_owner(uuid)
      raise e unless rerouted

      rerouted
    end

    # Read one machine from a specific cluster node through that node's own
    # client (or the endpoint client when the endpoint itself serves that
    # node). The warm route stores the node NAME: a discovered address or an
    # override host goes stale when addresses move, while the name stays the
    # cluster's own fact and every arm re-resolves it.
    def read_vm_on_node(uuid, node_name)
      # The whole read ladder speaks the canonical (lower) node name: the
      # machine states its own name however its OS spells it, while
      # discovery, per-node clients, overrides and the warm route all key lower.
      owner = node_name.to_s.strip.downcase
      drop_hypervisor_list_unless_named(owner)
      override = node_override(owner)
      return read_vm_via_override(uuid, owner, override) if override
      return read_vm_via_endpoint(uuid, owner) if endpoint_serves_node?(owner)

      read_vm_via_discovered_address(uuid, owner)
    end

    private

    # The route's own key rides the connection fingerprint: any connection
    # edit reads live, and a route resolved under one set of credentials never
    # answers a lookup under another.
    def cluster_route_cache_key(uuid)
      "foreman_hyperv/cluster-machine-route/#{id}/#{uuid.to_s.strip.downcase}/" \
        "#{connection_fingerprint(hyperv_node_overrides)}"
    end

    # The cluster's roles keyed by BOTH identities that name a machine: the
    # reported machine id (case-insensitively) and the group name the cluster
    # builds from the machine's name. :not_a_cluster and nil name different
    # operator actions; only the empty index answers "no role".
    def cluster_role_index
      return @cluster_role_index if instance_variable_defined?(:@cluster_role_index)

      @cluster_role_index = build_cluster_role_index
    end

    # The verdicts come from LIVE reads: fog's supports_clusters? answers
    # true/false when it could tell and nil when it could not (a transport
    # error). A nil is unknown and stays unknown — a flap must not memoize
    # "Stand-alone" for a clustered machine.
    def build_cluster_role_index
      lane = take_pipelined_role_read
      return index_cluster_roles(lane) if lane

      membership = cluster_membership_confirmed?
      return :not_a_cluster if membership == false

      if membership.nil?
        logger.warn "The instance list could not tell whether #{name} is a cluster; the role index stays unknown"
        return nil
      end

      index_cluster_roles(read_cluster_roles)
    rescue StandardError => e
      # "Could not answer" stays its own answer; a raising probe rides here too.
      logger.warn "The instance list could not read cluster roles for #{name}: " \
                  "#{e.class}: #{e.message.to_s.lines.first.to_s.strip}"
      nil
    end

    # The lane's roles, or nil for "no lane". A failed lane is named once, then
    # answers nil so the sequential path — and its retry — still runs.
    def take_pipelined_role_read
      return nil unless instance_variable_defined?(:@listing_pipeline) && @listing_pipeline

      ForemanHyperv::LaneTake.take(name, 'cluster role read', 'reading cluster roles synchronously') do
        @listing_pipeline.take_role_lane
      end
    end

    # The lane's read body, on the pipeline's own fresh client (the
    # one-client-one-thread WinRM rule), normalized like the sequential read.
    # The Index walks the roles for MEMBERSHIP, not owners: the per-group
    # owner read is skipped (preferred names answer empty), and Show/Edit's
    # per-machine reads — the ones that need owners — carry the default.
    def pipelined_role_read(roles_client)
      Array(roles_client.cluster_virtual_machine_roles.all(include_owners: false)).flatten.compact
    end

    # Roles keyed by BOTH identities that name a machine — the shared body of
    # the lane and sequential indexes, so the two paths cannot drift.
    def index_cluster_roles(roles)
      roles.each_with_object({}) do |role, index|
        role_id = role.virtual_machine_id
        index[role_id.to_s.downcase] = role if role_id.present?
        role_name = role.name.to_s
        index[role_name] = role if role_name.start_with?(ROLE_NAME_PREFIX)
      end
    end

    # The probe answers true/false when fog could tell and nil when it could
    # not. A confident answer IS the verdict — fog memoises a confident false,
    # so a second probe would read the memo after a wasted pause; only a nil
    # earns the pause and one more ask. Two nils are unknown, never a verdict.
    def cluster_membership_confirmed?
      answer = client.supports_clusters?
      return answer unless answer.nil?

      flap_pause
      client.supports_clusters?
    end

    # The roles listing retried once on a raise — the same flap, the same
    # pause. A read that raises through the retry re-raises the original error.
    # The Index's membership walk skips the per-group owner read; the
    # per-machine reads that need owners carry the default.
    def read_cluster_roles
      read_through_flap(FLAP_READ_ATTEMPTS) do
        Array(client.cluster_virtual_machine_roles.all(include_owners: false)).flatten.compact
      end
    end

    # The pause between retry attempts, on its own method so tests pin the CALLS
    # without running the clock. The role index, the gate's re-ask and the
    # listing retry wait out the same transport flap; one flap, one pause.
    def flap_pause
      sleep Hyperv::FLAP_RETRY_DELAY_SECONDS
    end

    # Put the machine into the cluster and PROVE it: the write's silence is not
    # success and its exception is not failure. Only finding the role by the
    # machine's id in a readback answers yes. Anything else is indeterminate:
    # the strand record goes to the log and StrandIndeterminate stops the
    # caller from tearing anything down.
    def add_cluster_role_proven(vm, service: client, target: vm.computer_name)
      send_error = nil
      begin
        # Everything from here on is post-send: every exception class — including
        # fog's decode error on a success — belongs to the readback, not a rollback.
        service.add_cluster_virtual_machine_role(id: vm.id, computer_name: target)
      rescue StandardError => e
        send_error = e
      end

      deadline = readback_clock + ROLE_READBACK_BUDGET_SECONDS
      loop do
        found, readback_error = readback_finds_role?(vm)
        return true if found

        send_error ||= readback_error

        remaining = deadline - readback_clock
        break if remaining <= 0

        sleep([ROLE_READBACK_POLL_SECONDS, remaining].min)
      end

      record_role_strand(vm, send_error)
      raise StrandIndeterminate.new(strand_message_template(send_error), strand_message_params(vm, send_error))
    end

    # The proof-wait's clock: monotonic, and alone on its own seam so the
    # suite pins the budget's shape without running it.
    def readback_clock
      Process.clock_gettime(Process::CLOCK_MONOTONIC)
    end

    # One pass of the proof: a role counts as found when it carries the
    # machine's id, or when the id is empty and the role's name matches.
    def readback_finds_role?(vm)
      roles = Array(client.cluster_virtual_machine_roles.all(vm_id: vm.id)).flatten.compact
      wanted_role_name = "#{ROLE_NAME_PREFIX}#{vm.name}"
      found = roles.any? do |role|
        role_id = role.virtual_machine_id
        if role_id.presence
          role_id.to_s.casecmp(vm.id.to_s).zero?
        else
          role.name.to_s.casecmp(wanted_role_name).zero?
        end
      end
      [found, nil]
    rescue StandardError => e
      # A readback that cannot answer is not an absent readback.
      [false, e]
    end

    # The strand record: what was asked for, where the machine was left, and
    # why the plugin will not guess.
    def record_role_strand(vm, error)
      logger.warn format(
        'Hyper-V cluster role strand: virtual machine %<uuid>s (name %<name>s) at %<path>s was asked ' \
        'to join the cluster and the outcome is unproven (%<reason>s). Left untouched: machine, disks, ' \
        'role. An operator must reconcile it by hand.',
        uuid: sanitize_text(vm&.id), name: sanitize_text(vm&.name), path: sanitize_text(vm&.path),
        reason: strand_reason(error)
      )
    end

    # Either the send's own first line, or the fact that no readback answered.
    def strand_reason(error)
      return 'readback-empty' unless error

      "#{sanitize_text(error.class.name)}: #{sanitize_text(error.message.to_s.lines.first)}"
    end

    def strand_message_template(error)
      error ? ROLE_STRAND_FAILURE : ROLE_STRAND_EMPTY
    end

    def strand_message_params(vm, error)
      base = {
        uuid: sanitize_text(vm&.id),
        path: sanitize_text(vm&.path),
        name: sanitize_text(vm&.name)
      }
      if error
        base[:error_class] = sanitize_text(error.class.name)
        base[:first_line] = sanitize_text(error.message.to_s.lines.first)
      end
      base
    end

    # The shared sanitizer rides ForemanHyperv::Text (the transfer store and
    # the fog extensions reach it there); this private keeps the call short
    # for the modules included into Hyperv, where refusals are raised from.
    def sanitize_text(text)
      ForemanHyperv::Text.sanitize(text)
    end

    # Takes the clustered role off a machine, leaving the machine alone. A role
    # the cluster will not give up stops the teardown. The node-identity
    # candidates are validated against NODE_NAME_SHAPE before anything is sent;
    # fog's own removal performs the server-side guard and readback.
    def remove_cluster_role(vm)
      node = (vm.owner_node.presence || vm.computer_name).to_s.strip
      service = vm.service || client

      ForemanHyperv::InputValidation.validate_id!(vm.id)

      identity = node_override(node).to_s.split(':', 2).first.to_s
      # An IPv4 override is an address, not a name: splitting it on the dot
      # would hand the removal guard a fragment ("192") as a node name.
      host = plain_ipv4?(identity) ? nil : identity.split('.').first
      candidates = [node, host].reject { |c| c.to_s.empty? }
      candidates.each do |candidate|
        unless candidate.match?(NODE_NAME_SHAPE)
          raise ForemanHyperv::OperationRefused,
                _('Refusing to remove a cluster role while the target node name is not a name this ' \
                  'plugin can put through its identity guard; nothing was asked of the host with that name')
        end
      end

      begin
        service.remove_cluster_virtual_machine_role(id: vm.id, computer_name: node, expected_node: candidates)
      rescue StandardError => e
        logger.warn "The Hyper-V cluster would not release the role: #{e.class}"
        raise Foreman::Exception,
              _('Refusing to delete a clustered virtual machine while the cluster still holds its role')
      end
    end

    # The machine as the node that owns it right now sees it, or nil when no
    # cluster role claims it. The node is dialed by name; read_vm_on_node
    # resolves behind it — the override host, the endpoint's own host for its
    # own node, or the cluster's client-role address.
    def vm_from_cluster_owner(uuid)
      # Checked before the StandardError rescue can fold it into nil: a hostile
      # id must raise, not answer "no owner".
      ForemanHyperv::InputValidation.validate_id!(uuid)
      return nil unless client.supports_clusters?

      role = [client.cluster_virtual_machine_roles.all(vm_id: uuid)].flatten.compact.first
      return nil unless role&.owner_node

      read_vm_on_node(uuid, role.owner_node)
    rescue StandardError => e
      raise if e.is_a?(ForemanHyperv::UnsafeIdentifier)

      # A refusal to compose is a decision, not an unreadable wire: it travels
      # up as itself instead of the nil that says "no owner answered".
      raise if e.is_a?(ForemanHyperv::OperationRefused)

      logger.warn "Clustered lookup of virtual machine #{uuid} failed: #{e.message.lines.first}"
      nil
    end

    def read_vm_via_override(uuid, owner, override)
      identity_host = override.split(':', 2).first
      logger.info "Virtual machine #{uuid} is owned by cluster node #{owner}, reading via override endpoint"
      vm = client_for_node(owner).servers.get(uuid, computer_name: identity_host)
      cache_cluster_route(uuid, owner)
      vm
    end

    def read_vm_via_endpoint(uuid, owner)
      logger.info "Virtual machine #{uuid} is owned by this endpoint's own node, reading it here"
      vm = client.servers.get(uuid, computer_name: endpoint_host_name)
      cache_cluster_route(uuid, owner)
      vm
    end

    def read_vm_via_discovered_address(uuid, owner)
      address = discover_node_address(owner)
      logger.info "Virtual machine #{uuid} is owned by cluster node #{owner}, reading at cluster address"
      vm = client_for_node(owner).servers.get(uuid, computer_name: address)
      cache_cluster_route(uuid, owner)
      vm
    end
  end
end
