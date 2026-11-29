# frozen_string_literal: true

module ForemanHyperv
  # Which address a node is dialed at, and with what client. A failover
  # cluster answers about its machines from any node, but one WinRM endpoint
  # answers one machine: the host it dials. This module owns where node
  # addresses come from — the operator's NODE = host[:port] overrides first,
  # then the cluster's client-role interface read, never a guess — and what is
  # refused on the way: a node with no client-role address, more than one
  # candidate, or an address this transport cannot verify is refused by name
  # and reason. The composed clients carry the resource's own transport and
  # trust settings, and the validated transport matrix is enforced on the
  # COMPOSED endpoint before anything is dialed. All private.
  module NodeAddressing
    # The enforcement point: the check runs on the COMPOSED endpoint, not the
    # identity source — an https resource would otherwise compose an https node
    # endpoint and simply WORK, unvalidated. The measured matrix validated two
    # families: http+negotiate for any identity, and https+hostname-verification
    # against an explicit CA trust. Every other composition stays refused.
    NODE_ENDPOINT_REFUSAL =
      N_('Refusing to reach a cluster node through %<endpoint>s: the composed ' \
         'per-node endpoint uses a transport the (w) matrix did not validate. Only ' \
         'http, and https with a certificate-verifiable name and a ' \
         'hyperv_ca_trust_path or the hyperv_ssl_verify opt-out, are composed. ' \
         'No node operation was attempted.')

    # HTTPS with negotiate over an IPv4 identity was the measured dead end: an
    # IPv4 identity gives the node certificate no hostname to verify against.
    # The refusal fired while verification is ON names hyperv_ssl_verify as the
    # lever, so the text never sells a dead end that a checkbox now opens.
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

    # A create routed to a named node takes its config root from the ROUTED
    # NODE's own read — a host's answer is its own, and the endpoint's read
    # could name another machine's local disk. A node answering no root is
    # refused, not guessed — STORAGE_BLANK_PATH_REFUSAL's fact, arriving by route.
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
    # casing), values exactly as written. A node named twice: the last line
    # wins — both passed the same shape check, and refusing the save over
    # which-of-two would punish the trailing comment-out.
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

    # The composed per-node endpoint: scheme and port from the compute
    # resource; identity the override value or the cluster's client-role
    # address — never the role's unqualified name; path /wsman. The transport
    # check runs on this composition, and an unparseable endpoint has no
    # measured scheme either, so it refuses too.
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
        # The operator's explicit opt-out composes https for ANY identity, exactly
        # as http does — hostname verification is the thing switching verification
        # off removes, so it can no longer be the refusal's reason. The
        # scheme-sanity refusal is NOT relaxed: the opt-out is about certificate
        # trust, not garbage URLs.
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

    # A SEPARATE Fog::Compute per node: hyperv_host is never passed, so the
    # endpoint arrives complete. An https composition arrives here only with a
    # named CA file or under the opt-out, and fog's default trust store does not
    # see the system anchors on this platform, so the named file rides in every
    # case. One instance per node — the "exactly one connection" contract is
    # about THIS instance.
    def client_for_node(node_name)
      @node_clients ||= {}
      @node_clients[node_name.to_s.strip.downcase] ||=
        ForemanHyperv::ClientRegistry.track(Fog::Compute.new(fog_client_options(node_endpoint(node_name))))
    end

    # The config root of a routed create is read FROM THE NODE, through the
    # same client the machine rides. A node answering no root is refused, not
    # guessed, and a read that cannot answer travels up untouched. servers.new
    # has sent nothing before this, so the refusal has nothing to tear down.
    def routed_config_root(node_client, node_name)
      root = node_client.hosts.first.virtual_machine_path
      return root if root.to_s.strip.present?

      raise ForemanHyperv::OperationRefused, format(ROUTED_CONFIG_ROOT_REFUSAL, node: node_name)
    end

    # An INDEPENDENT client for the same endpoint: the WinRM layer under a fog
    # client is per-connection scratch, so a second thread mid-read must NOT
    # share the client — it gets its own, with trust, opt-out and waits
    # identical by construction (both from fog_client_options). Never cached;
    # the caller owns it. Composing it DOES note the endpoint's self-reported
    # names — the identity it reports is the endpoint's either way.
    def fresh_endpoint_client
      note_endpoint_self_names(Fog::Compute.new(fog_client_options(url)))
    end

    # -- the address the cluster gives its own nodes ---------------------

    # One shell, one JSON answer, per the measured cluster-read rules: the
    # answering cluster is witnessed FIRST; both legs are wrapped in @ because
    # PowerShell collapses an empty pipeline to $null and a one-element
    # ConvertTo-Json to a bare object; the network Role is joined server-side
    # (the raw Roles came back EMPTY, measured); Node and Network arrive as
    # STRINGS; no early-terminating Select-Object (measured to kill pipelines).
    # The whole body runs inside a scriptblock invocation, so the preference
    # change stays local to this shell and never mutates the runspace global.
    def cluster_node_address_script
      <<~SCRIPT
        & {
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
        }
      SCRIPT
    end

    # label → candidate addresses, and the envelope refusal. One read per
    # compute-resource instance — the whole cluster answers — and a refusal is
    # cached too: a cluster that could not answer once has not learned anything
    # between two decisions in the same request.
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

    # The node's dialable address as the cluster states it, or a refusal
    # naming node and reason — never a guess. The pick rule is measured: an
    # interface counts for placement traffic only when its cluster network
    # carries Role = 3 (cluster AND client). The node is named downcased so the
    # operator can grep the refusal for the name they typed.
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

    # The read and its envelope, refuse-don't-guess: silence, undecodable JSON,
    # a missing cluster witness, and an answering cluster with no interfaces
    # each refuse before any node is picked; a collapsed one-element answer is
    # normalised back to a list (measured). Returns label → [addresses, saw-role?].
    def read_cluster_node_addresses
      raise ForemanHyperv::OperationRefused, NODE_ADDRESS_CLIENT_REFUSAL unless client.respond_to?(:run_cmd)

      # The raw answer rides the scoped cache for one TTL — the envelope checks
      # run on every call regardless: a cached answer is re-tested, never
      # trusted, and a raised read stored nothing.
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

    # Keep the self-reported names an ENDPOINT fog client carries; older fog
    # answers nothing and the identity rule degrades to the URL. Written where
    # the endpoint itself is dialled, never by per-node clients, whose
    # self-report names that NODE. Forcing the resource's own client inside a
    # listing would add a fifth serial dial to a request already running four.
    def note_endpoint_self_names(fog_client)
      return fog_client unless fog_client.respond_to?(:local_host_names)

      names = fog_client.local_host_names
      @endpoint_self_names = names.dup.freeze if names.present?
      fog_client
    end

    # Whether the role's owner is the node this endpoint itself serves — the
    # ONE rule behind the bootdisk ride, the owner-node read and the listing's
    # skip. Matched case-insensitively against the names the endpoint REPORTED
    # for itself at connect (the only ones that survive an IP or CNAME URL) and
    # the URL host and its first label. A first-label collision answers TRUE;
    # the safety is downstream: GUIDs are unique and a wrong node answers
    # NotFound, folding the owner read to nil. A miss, never a wrong machine.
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
