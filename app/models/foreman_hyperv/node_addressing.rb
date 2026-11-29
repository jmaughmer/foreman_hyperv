# frozen_string_literal: true

module ForemanHyperv
  # Which address a node is dialed at, and with what client.
  #
  # A failover cluster answers about its machines from any node, but one WinRM
  # endpoint answers one machine: the host it dials. Every node-routed operation
  # therefore needs an address, and this module owns where addresses come from
  # and what is refused on the way — the operator's NODE = host[:port] overrides
  # first, then the cluster's own client-role interface read, and never a guess.
  # A node with no client-role address, with more than one candidate, or with an
  # address this transport cannot verify is refused by name and reason, because
  # dialling the wrong host means running the command on the wrong machine.
  #
  # The clients composed here carry the resource's own transport and trust
  # settings, and the validated transport matrix is enforced on the COMPOSED
  # endpoint rather than on the identity that fed it: an https resource that
  # would compose an https node endpoint is asked the https question, and a
  # composition outside the matrix is refused before anything is dialed.
  #
  # Included into ForemanHyperv::Hyperv: every method here stays private on the
  # model and reads settings, cache and logging through it.
  module NodeAddressing

    # The enforcement point: the check runs on the
    # COMPOSED endpoint, not the identity source — the compute resource
    # supplies scheme and TLS, so an https resource would otherwise compose an
    # https node endpoint and simply WORK, unvalidated. The measured transport
    # matrix validated exactly two families: http with negotiate for any
    # identity, by address or by name (OK on all three nodes), and https with
    # hostname verification against an explicit CA trust (OK on all three
    # nodes once the CA file was wired). Every other
    # composition stays refused, and the refusal names it out loud.
    NODE_ENDPOINT_REFUSAL =
      N_('Refusing to reach a cluster node through %<endpoint>s: the composed ' \
         'per-node endpoint uses a transport the (w) matrix did not validate. Only ' \
         'http, and https with a certificate-verifiable name and a ' \
         'hyperv_ca_trust_path or the hyperv_ssl_verify opt-out, are composed. ' \
         'No node operation was attempted.')

    # HTTPS with negotiate over an IPv4 identity was the measured dead end:
    # an IPv4 identity gives the node certificate no hostname to verify
    # against. The fix is handed to the operator: the refusal fired while
    # verification is ON names hyperv_ssl_verify as the lever, so the text
    # never sells a dead end that a checkbox now opens.
    NODE_TLS_IP_REFUSAL =
      N_('Refusing to reach %<endpoint>s over https: an IPv4 identity gives the ' \
         'certificate no hostname to verify against (the (w) transport matrix found ' \
         'no hostname-verified path to an IP endpoint). A hyperv_node_overrides ' \
         'entry naming the node with a verifiable hostname composes, or the ' \
         'hyperv_ssl_verify opt-out composes it as it stands — verification off is ' \
         'the operator’s deliberate choice, never this plugin’s. No node operation ' \
         'was attempted.')

    # The other half of the verified-https case: the chain verified ONLY
    # against the explicit CA file; fog's default store does not see the
    # system anchors on this platform (measured). Naming the
    # CA file is no longer the only lever left, so the text says so.
    NODE_TLS_TRUST_REFUSAL =
      N_('Refusing to reach %<endpoint>s over https: hyperv_ca_trust_path is ' \
         'not set on this compute resource, so the node certificate has nothing ' \
         'to verify against — the (w) matrix validated https only with an ' \
         'explicit CA trust. Either name the CA file, or take the ' \
         'hyperv_ssl_verify opt-out — verification off is the operator’s ' \
         'deliberate choice, never this plugin’s. No node operation was ' \
         'attempted.')

    # The address the cluster gives its own nodes is a fact with a
    # shape; anything outside the shape is REFUSED naming the node and the
    # reason (the capacity-read discipline), never guessed.
    NODE_ADDRESS_REFUSAL =
      N_('Refusing to address cluster node %<node>s: %<reason>s ' \
         'No node operation was attempted.')
    NODE_ADDRESS_CLIENT_REFUSAL =
      N_('the cluster’s own network interfaces could not be read through ' \
         'this compute resource’s client, so the node has no address to dial.')
    NODE_ADDRESS_NO_ROWS =
      N_('the cluster’s network-interface read names no interface for it, so it ' \
         'has no client-reachable address to dial.')
    NODE_ADDRESS_NO_CLIENT_ROLE =
      N_('its cluster network interfaces sit on no client-role (Role 3) ' \
         'cluster network, so it has no address reachable from outside the ' \
         'cluster — a hyperv_node_overrides entry naming the node carries ' \
         'placement traffic there.')
    NODE_ADDRESS_AMBIGUOUS =
      N_('more than one client-role address answered for it (%<candidates>s) — ' \
         'refusing to pick between them; a hyperv_node_overrides entry states ' \
         'the operator’s choice.')
    NODE_ADDRESS_NOT_IPV4 = 'its client-role address %<address>s is not a plain IPv4 address, and ' \
                            'this plugin dials discovered nodes by IPv4 only.'

    # A create ROUTED to a named node used to take
    # its config root from the endpoint's own hypervisor read even when no volume
    # was placed — a different machine's answer, and possibly that machine's
    # local disk, landing the config files off the node that owns and runs the
    # machine. The routed node's own read answers instead, and a node that
    # answers no root is refused, not guessed — the same one-node-local-disk
    # fact STORAGE_BLANK_PATH_REFUSAL refuses for volumes, arriving from the
    # route instead of from the volume.
    ROUTED_CONFIG_ROOT_REFUSAL =
      N_('Refusing to create the virtual machine on the routed node ' \
         '%<node>s: the node answers no virtual machine config root, and the ' \
         'compute resource’s endpoint answers a different machine’s root — a ' \
         'guessed root lands the config files on one machine’s local disk, off ' \
         'the node that owns the machine. Nothing was asked of the host and ' \
         'nothing was created.')

    private

    # -- the operator node→endpoint override ---------------------------

    # The attribute parsed: downcased node names (the role carries NETBIOS
    # casing; the operator may type any), values exactly as written. A node
    # named twice means the last line wins — both were seen by the same shape
    # check, and refusing the save over which-of-two was meant would punish
    # the trailing comment-out with an error.
    def node_override_map
      @node_override_map ||= hyperv_node_overrides.to_s.each_line.filter_map do |line|
        next if line.strip.empty?

        node, value = line.split('=', 2)
        next if node.nil? || value.nil? || node.strip.empty? || value.strip.empty?

        [node.strip.downcase, value.strip]
      end.to_h
    end

    def node_override(node_name)
      node_override_map[node_name.to_s.strip.downcase]
    end

    # The composed per-node endpoint: scheme and port come from the
    # compute resource; the identity is the override value or the
    # address the cluster gives the node — never the role's
    # unqualified name. The path is /wsman because WinRM always answers
    # there. The transport check is on this composition, and an unparseable
    # endpoint has no measured scheme either, so it refuses too.
    def node_endpoint(node_name)
      override = node_override(node_name)
      identity_host, identity_port =
        if override
          override.split(':', 2)
        else
          [discover_node_address(node_name), nil]
        end
      base = begin
        URI.parse(url.to_s)
      rescue URI::Error
        nil
      end
      composed = format('%<scheme>s://%<host>s:%<port>s/wsman',
                        scheme: base&.scheme,
                        host: identity_host,
                        port: identity_port || base&.port)
      case base&.scheme
      when 'http'
        composed
      when 'https'
    # The operator's explicit opt-out composes https for ANY
    # identity, exactly as http does — hostname verification is the exact
    # thing switching verification off removes, so it can no longer be the
    # refusal's reason, and fog carries the opt-out on the wire. The
    # scheme-sanity refusal below is NOT relaxed: the opt-out is about
    # certificate trust, not about garbage URLs.
        unless hyperv_ssl_verify == false
          if plain_ipv4?(identity_host)
            raise ForemanHyperv::OperationRefused, format(NODE_TLS_IP_REFUSAL, endpoint: composed)
          end

          if hyperv_ca_trust_path.blank?
            raise ForemanHyperv::OperationRefused, format(NODE_TLS_TRUST_REFUSAL, endpoint: composed)
          end
        end

        composed
      else
        raise ForemanHyperv::OperationRefused, format(NODE_ENDPOINT_REFUSAL, endpoint: composed)
      end
    end

    # A SEPARATE Fog::Compute per node: hyperv_host is never passed, so
    # fog cannot compose an endpoint from it behind our back; the endpoint
    # arrives complete. An https composition arrives here only with a named CA
    # file or under the opt-out (node_endpoint), and fog's default trust
    # store does not see the system anchors on this platform, so the
    # named file rides the option in every case and the opt-out rides when
    # taken. One instance per node per resource, so one connection cache per
    # node — the "exactly one connection" contract is about THIS instance.
    def client_for_node(node_name)
      @node_clients ||= {}
      @node_clients[node_name.to_s.strip.downcase] ||=
        Fog::Compute.new(fog_client_options(node_endpoint(node_name)))
    end

    # The config root of a create routed to a node is read FROM THE
    # NODE, through the same client the machine rides — a host's
    # VirtualMachinePath is its own, and the endpoint's hypervisor read answers
    # the endpoint's machine, not the routed one. A node answering no root is
    # refused, not guessed ( doctrine), and a read that cannot answer at
    # all (transport, refusal) travels up untouched: an unanswered read is no
    # answer either, and the create must not stand on it. servers.new has sent
    # nothing before this, so the refusal has nothing to tear down.
    def routed_config_root(node_client, node_name)
      root = node_client.hosts.first.virtual_machine_path
      return root if root.to_s.strip.present?

      raise ForemanHyperv::OperationRefused, format(ROUTED_CONFIG_ROOT_REFUSAL, node: node_name)
    end

    # An INDEPENDENT client for the same endpoint the resource's own
    # client dials. The WinRM layer underneath a fog client is per-connection
    # scratch (the codegen shell's script file, the operation's receive
    # state), so a second thread reading the endpoint while the first is
    # mid-read must NOT share the client — it gets its own. Trust, opt-out and
    # waits are identical by construction: both clients come from
    # fog_client_options. Never cached; the caller owns this one and every hop
    # on it is bounded by the waits, so a discarded speculative read
    # cannot outlive the request that started it.: composing it DOES
    # note the endpoint's self-reported names on the resource (that is how a
    # pipeline-backed listing knows the endpoint's own node) — the copy is
    # uncached, the identity it reports is the endpoint's either way.
    def fresh_endpoint_client
      note_endpoint_self_names(Fog::Compute.new(fog_client_options(url)))
    end

    # -- the address the cluster gives its own nodes ---------------------

    # One shell, one JSON answer, per the measured cluster-read rules: the
    # answering cluster is witnessed FIRST (an empty interface list from a
    # cluster that answered is a contradiction the caller refuses, and it is
    # only visible next to the name); both legs are wrapped in @ because
    # PowerShell collapses an empty pipeline to $null and a one-element
    # ConvertTo-Json to a bare object; the network Role is joined
    # server-side because the raw MSCluster_NetworkInterface Roles came back
    # EMPTY on this build (measured through the MSI install), while cmdlets
    # full shape; Node and Network arrive as STRINGS, not objects — reading
    #.Node.Name read empty on the live cluster (the row that caught this)
    # and a silently empty label would drop every interface off the map;
    # and no early-terminating Select-Object anywhere (measured: it kills
    # cluster cmdlet pipelines).
    def cluster_node_address_script
      <<~SCRIPT
        $WarningPreference = 'SilentlyContinue'
        $cluster = Get-Cluster
        $networkRoles = @{}
        @(Get-ClusterNetwork) | ForEach-Object { $networkRoles[[string]$_.Name] = $_.Role }
        $interfaces = @(@(Get-ClusterNetworkInterface) | ForEach-Object {
          [PSCustomObject]@{
            node = [string]$_.Node
            adapter = [string]$_.Name
            network = [string]$_.Network
            address = [string]$_.Address
            netRole = $networkRoles[[string]$_.Network]
          }
        })
        @{ clusterName = [string]$cluster.Name; interfaces = $interfaces } | ConvertTo-Json -Compress -Depth 4
      SCRIPT
    end

    # label → candidate addresses, and the envelope refusal. One read per
    # compute-resource instance: the whole cluster answers, so two lookups
    # are not two reads — and a refusal is cached too, because a cluster
    # that could not answer once has not learned anything between two
    # decisions in the same request.
    def cluster_node_addresses
      unless defined?(@cluster_node_addresses)
        @cluster_node_address_refusal = nil
        begin
          @cluster_node_addresses = read_cluster_node_addresses
        rescue ForemanHyperv::OperationRefused => e
          @cluster_node_addresses = {}
          @cluster_node_address_refusal = e.message
        end
      end
      @cluster_node_addresses
    end

    # The node's dialable address as the cluster itself states it, or a
    # refusal that names the node and the reason — never a guess. The pick
    # rule is the measured one: an interface counts for placement traffic
    # only when its cluster network carries Role = 3 (cluster AND client);
    # the internal-only net (Role 1) holds addresses no client can dial.
    # The node is named downcased: the cluster answers in NETBIOS casing,
    # the map's keyspace is downcased, and the operator must be able to
    # grep the refusal for the name they typed.
    def discover_node_address(node_name)
      node = node_name.to_s.strip.downcase
      if cluster_node_addresses && @cluster_node_address_refusal
        raise ForemanHyperv::OperationRefused,
              format(NODE_ADDRESS_REFUSAL, node: node, reason: @cluster_node_address_refusal)
      end

      seen = @cluster_node_addresses[node.split('.').first]
      if seen.nil?
        raise ForemanHyperv::OperationRefused,
              format(NODE_ADDRESS_REFUSAL, node: node, reason: NODE_ADDRESS_NO_ROWS)
      end

      candidates, client_role = seen
      unless client_role
        raise ForemanHyperv::OperationRefused,
              format(NODE_ADDRESS_REFUSAL, node: node, reason: NODE_ADDRESS_NO_CLIENT_ROLE)
      end

      if candidates.size > 1
        ambiguous = format(NODE_ADDRESS_AMBIGUOUS, candidates: candidates.join(', '))
        raise ForemanHyperv::OperationRefused, format(NODE_ADDRESS_REFUSAL, node: node, reason: ambiguous)
      end

      address = candidates.first
      unless plain_ipv4?(address)
        not_ipv4 = format(NODE_ADDRESS_NOT_IPV4, address: address)
        raise ForemanHyperv::OperationRefused, format(NODE_ADDRESS_REFUSAL, node: node, reason: not_ipv4)
      end

      address
    end

    # A plain dotted-quad IPv4 address, and nothing the wire can also mean:
    # IPAddr does the parsing (a regex waved 999.999.999.999 through), the
    # dot count rules out the single-integer forms IPAddr accepts, and any
    # other family — IPv6, a mapping of one — is not what this plugin dials.
    def plain_ipv4?(address)
      address = address.to_s
      return false unless address.count('.') == 3

      IPAddr.new(address).ipv4?
    rescue IPAddr::Error
      false
    end

    # The read and its envelope, refuse-don't-guess: silence, undecodable
    # JSON, a missing cluster witness, and an answering cluster with no
    # interfaces at all each refuse before any node is picked; a collapsed
    # one-element answer is normalised back to a list (measured on this
    # build). Returns label → [candidate addresses, saw-client-role?].
    def read_cluster_node_addresses
      raise ForemanHyperv::OperationRefused, NODE_ADDRESS_CLIENT_REFUSAL unless client.respond_to?(:run_cmd)

    # W6: the raw answer rides the scoped cache for one TTL — the envelope
    # checks below run on every call regardless, so a cached answer is
    # re-tested, never trusted, and a read that raised stored nothing.
      reply = begin
        cache.cache(node_addresses_cache_key) do
          client.run_cmd(cluster_node_address_script, _skip_json: true).stdout.to_s.strip
        end
      rescue StandardError => e
        raise ForemanHyperv::OperationRefused,
              format(_('the cluster address read did not answer (%<error>s).'), error: e.class)
      end
      parsed = begin
        Fog::JSON.decode(reply)
      rescue StandardError
        raise ForemanHyperv::OperationRefused, _('the cluster address read answered no decodable JSON.')
      end
      unless parsed.is_a?(Hash)
        raise ForemanHyperv::OperationRefused, _('the cluster address read answered no decodable JSON.')
      end

      if parsed['clusterName'].to_s.strip.empty?
        raise ForemanHyperv::OperationRefused,
              _('the answer names no answering cluster, so its interface list proves nothing.')
      end

      rows = case parsed['interfaces']
             when Array then parsed['interfaces']
             when Hash then [parsed['interfaces']]
             else []
             end
      if rows.empty?
        raise ForemanHyperv::OperationRefused,
              format(_('%{cluster} answered with no cluster network interfaces at all — a cluster ' \
                       'that answers and names no interface is a contradiction, not an empty directory.'),
                     cluster: parsed['clusterName'])
      end

      rows.each_with_object({}) do |row, map|
        next unless row.is_a?(Hash)

        label = row['node'].to_s.strip.split('.').first.to_s.downcase
        next if label.empty?

        candidates, client_role = map.fetch(label, [[], false])
        address = row['address'].to_s.strip
        if row['netRole'].to_i == 3
          candidates << address unless candidates.include?(address)
          client_role = true
        end
        map[label] = [candidates, client_role]
      end
    end

    # Keep the self-reported names an ENDPOINT fog client carries
    # (fog answers them from; older fog has no such method, answers
    # nothing, or — discovery failed — an empty list, and in every one of
    # those cases the note is not written and the identity rule below
    # degrades to the URL). Written at the two places the endpoint itself is
    # dialed — the resource's own client and the pipeline's fresh copies —
    # and NOT by the per-node clients: a node client's self-report names
    # that NODE, not the endpoint. This note is the rule's only way to get
    # the names without dialing: the listing may already be answered by the
    # pipeline's copies, and forcing the resource's own client inside a
    # listing would add a fifth serial dial to a request that has four in
    # flight. Returns the client so the composing call sites stay
    # expressions.
    def note_endpoint_self_names(fog_client)
      return fog_client unless fog_client.respond_to?(:local_host_names)

      names = fog_client.local_host_names
      @endpoint_self_names = names.dup.freeze if names.present?
      fog_client
    end

    # Whether the role's owner is the node this endpoint itself serves —
    # the ONE rule behind the bootdisk ride, the
    # owner-node read, and the cluster listing's skip of the endpoint's own
    # node. It matches, case-insensitively, against the names the endpoint
    # REPORTED for itself at connect when an endpoint dial answered them
    # (note_endpoint_self_names) — those are the only names that survive an
    # IP or CNAME URL, because matched as a node name the URL host of
    # 192.0.2.5 reduces to its first label, '192' — and, always, against the
    # URL host itself and that first label, the documented fallback that is
    # the whole rule when fog reports nothing. A first-label collision
    # across two domains answers TRUE — the rule itself does not reject the
    # collision. The safety lives downstream: GUIDs are unique and a node
    # that does not host the GUID answers NotFound, so the trusting owner
    # read folds to nil and the bootdisk drive calls ride the endpoint's
    # own machine rather than a fresh dial of the owner; the listing simply
    # skips the colliding node's own read. A miss at worst, never a wrong
    # machine.
    def endpoint_serves_node?(node_name)
      return false if node_name.blank?

      asked = node_name.to_s.strip.downcase
      return true if @endpoint_self_names&.include?(asked)

      endpoint = endpoint_host_name
      return false if endpoint.nil?

      asked == endpoint || asked == endpoint.split('.').first
    end
  end
end
