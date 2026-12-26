# frozen_string_literal: true

require 'resolv'

module ForemanHyperv
  # Which address a node is dialed at, and with what client: operator
  # NODE = host[:port] overrides first, then the cluster's client-role interface
  # read — never a guess. The transport matrix is enforced on the COMPOSED endpoint.
  module NodeAddressing
    NODE_ENDPOINT_REFUSAL =
      N_('Refusing to reach a cluster node through %{endpoint}: the composed ' \
         'per-node endpoint uses a transport this plugin has not validated. Only ' \
         'http, and https with a certificate-verifiable name and a ' \
         'hyperv_ca_trust_path or the hyperv_ssl_verify opt-out, are composed. ' \
         'No node operation was attempted.')

    NODE_TLS_IP_REFUSAL =
      N_('Refusing to reach %{endpoint} over https: an IPv4 identity gives the ' \
         'certificate no hostname to verify against (no hostname-verified path ' \
         'exists for an IP endpoint). A hyperv_node_overrides ' \
         'entry naming the node with a verifiable hostname composes, or the ' \
         'hyperv_ssl_verify opt-out composes it as it stands — verification off is ' \
         'the operator’s deliberate choice, never this plugin’s. No node operation ' \
         'was attempted.')

    NODE_TLS_TRUST_REFUSAL =
      N_('Refusing to reach %{endpoint} over https: hyperv_ca_trust_path is ' \
         'not set on this compute resource, so the node certificate has nothing ' \
         'to verify against — https is composed only with an explicit CA trust. ' \
         'Either name the CA file, or take the ' \
         'hyperv_ssl_verify opt-out — verification off is the operator’s ' \
         'deliberate choice, never this plugin’s. No node operation was ' \
         'attempted.')

    NODE_ADDRESS_REFUSAL =
      N_('Refusing to address cluster node %{node}: %{reason} ' \
         'No node operation was attempted.')
    NODE_ADDRESS_NO_ROWS =
      N_('the cluster’s network-interface read names no interface for it, so it ' \
         'has no client-reachable address to dial.')
    NODE_ADDRESS_NO_CLIENT_ROLE =
      N_('its cluster network interfaces sit on no client-role (Role 3) ' \
         'cluster network, so it has no address reachable from outside the ' \
         'cluster — a hyperv_node_overrides entry naming the node carries ' \
         'placement traffic there.')
    NODE_ADDRESS_AMBIGUOUS =
      N_('more than one client-role address answered for it (%{candidates}) — ' \
         'refusing to pick between them; a hyperv_node_overrides entry states ' \
         'the operator’s choice.')
    NODE_ADDRESS_NOT_IPV4 =
      N_('its client-role address %{address} is not a plain IPv4 address, and ' \
         'this plugin dials discovered nodes by IPv4 only.')

    NODE_ADDRESS_NO_DOMAIN =
      N_('Kerberos needs the full name of the node, and the URL of the compute ' \
         'resource gives no domain for it. Use the full name of a node in the ' \
         'URL, or add a hyperv_node_overrides entry with the full name.')
    NODE_KERBEROS_IP_REFUSAL =
      N_('Refusing to reach %{endpoint} with Kerberos: an IP address has no ' \
         'Kerberos service principal. Use a full node name in ' \
         'hyperv_node_overrides or the compute resource URL. No node operation ' \
         'was attempted.')

    ROUTED_CONFIG_ROOT_REFUSAL =
      N_('Refusing to create the virtual machine on the routed node ' \
         '%{node}: the node answers no virtual machine config root, and the ' \
         'compute resource’s endpoint answers a different machine’s root — a ' \
         'guessed root lands the config files on one machine’s local disk, off ' \
         'the node that owns the machine. Nothing was asked of the host and ' \
         'nothing was created.')

    # A SEPARATE Fog::Compute per node; one instance per node. Pooled under
    # the node's own endpoint URL when hyperv_keep_session is on (the pool is
    # inert while the setting is off).
    def client_for_node(node_name)
      @node_clients ||= {}
      normalized = node_name.to_s.strip.downcase.delete_suffix('.')
      cached = @node_clients[normalized]
      return cached if cached && node_client_reusable?(cached)

      endpoint = node_endpoint(node_name)
      key = session_pool_key(endpoint)
      @node_clients[normalized] = ForemanHyperv::ClientPool.checkout(key) do
        ForemanHyperv::ClientRegistry.track(Fog::Compute.new(fog_client_options(endpoint)), pool_key: key)
      end
    end

    # Never cached: a second thread must not share a client's per-connection WinRM scratch.
    def fresh_endpoint_client
      Fog::Compute.new(fog_client_options(url))
    end

    # Whether the endpoint itself is this node. A cluster endpoint is compared by its URL only;
    # a single host may also answer with its own name.
    def endpoint_serves_node?(node_name)
      return false if node_name.blank?

      asked = node_name.to_s.strip.downcase.delete_suffix('.')
      endpoint = endpoint_host_name
      # The short-name step is a hostname rule: an IPv4 endpoint has no first
      # label to skip to, and "192" must never answer for it.
      return true if endpoint && (asked == endpoint ||
                                  (!plain_ipv4?(endpoint) && asked == endpoint.split('.').first))

      return false if cluster_endpoint?

      # A client without the self-report vocabulary (an older fog) or one that
      # reported nothing leaves no note: the capability gate degrades to the
      # URL rule instead of guessing, and an empty answer is never pinned for
      # the instance's life.
      @endpoint_self_names ||= begin
        reported = client.local_host_names if client.respond_to?(:local_host_names)
        names = Array(reported).map { |n| n.to_s.strip.downcase.delete_suffix('.') }.reject(&:empty?)
        names.freeze if names.any?
      end
      @endpoint_self_names ? @endpoint_self_names.include?(asked) : false
    end

    private

    # Executor teardown closes a worker-owned client while the resource cache
    # still names it. Fog's reuse predicate is also its closed-state probe;
    # older doubles without the predicate retain the established cache behavior.
    def node_client_reusable?(client)
      return false if client.respond_to?(:closed?) && client.closed?

      !client.respond_to?(:reusable?) || client.reusable?
    rescue StandardError
      false
    end

    # Downcased node names; a node named twice keeps the last line.
    def node_override_map
      @node_override_map ||= hyperv_node_overrides.to_s.each_line.filter_map do |line|
        next if line.strip.empty?

        node, value = line.split('=', 2)
        next if node.nil? || value.nil? || node.strip.empty? || value.strip.empty?

        [node.strip.downcase.delete_suffix('.'), value.strip]
      end.to_h
    end

    def node_override(node_name)
      node_override_map[node_name.to_s.strip.downcase.delete_suffix('.')]
    end

    # Scheme and port from the compute resource, identity from the override or the
    # cluster's client-role address, path /wsman; the transport check runs here.
    def node_endpoint(node_name)
      override = node_override(node_name)
      identity_host, identity_port =
        if override
          Fog::Hyperv::Utils::HostInput.split_host_port(override)
        else
          [discover_node_address(node_name), nil]
        end
      compose_node_endpoint(identity_host, identity_port)
    end

    # The endpoint of a node: its name or address with the scheme and port of the resource, then
    # the transport checks. SCVMM mode uses it too.
    def compose_node_endpoint(identity_host, identity_port)
      base = begin
        URI.parse(url.to_s)
      rescue URI::Error
        nil
      end
      composed = format('%{scheme}://%{host}:%{port}/wsman',
                        scheme: base&.scheme,
                        host: identity_host,
                        port: identity_port || base&.port)
      if kerberos_transport? && Fog::Hyperv::Utils::HostInput.ip_literal?(identity_host)
        raise ForemanHyperv::OperationRefused.new(
          NODE_KERBEROS_IP_REFUSAL, endpoint: sanitize_text(composed)
        )
      end

      case base&.scheme
      when 'http'
        composed
      when 'https'
        # The opt-out composes https for ANY identity; it is about trust, not garbage URLs.
        unless hyperv_ssl_verify == false
          if plain_ipv4?(identity_host)
            raise ForemanHyperv::OperationRefused.new(NODE_TLS_IP_REFUSAL, endpoint: sanitize_text(composed))
          end

          if hyperv_ca_trust_path.blank?
            raise ForemanHyperv::OperationRefused.new(NODE_TLS_TRUST_REFUSAL, endpoint: sanitize_text(composed))
          end
        end

        composed
      else
        raise ForemanHyperv::OperationRefused.new(NODE_ENDPOINT_REFUSAL, endpoint: sanitize_text(composed))
      end
    end

    # A node answering no root is refused, not guessed.
    def routed_config_root(node_client, node_name)
      root = remember_node_host(node_client)&.virtual_machine_path
      return root if root.to_s.strip.present?

      raise ForemanHyperv::OperationRefused.new(ROUTED_CONFIG_ROOT_REFUSAL, node: sanitize_text(node_name))
    end

    # The host report of a node, read once per request. A failed read raises;
    # node_host answers nil for it instead.
    def remember_node_host(node_client)
      @node_hosts ||= {}.compare_by_identity
      return @node_hosts[node_client] if @node_hosts.key?(node_client)

      @node_hosts[node_client] = node_client.hosts.first
    end

    # One shell, one JSON answer: the answering cluster is witnessed FIRST, both legs
    # wrapped in @ (PowerShell collapses empty pipelines and one-element answers), the
    # Role joined server-side as strings, no early-terminating Select-Object, and the
    # preference change kept inside a scriptblock invocation.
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

    # Carries the translated reason to the place that raises. Foreman::Exception#message adds a
    # code and a class name, which must not appear inside another message.
    class NodeAddressesUnreadable < StandardError
      attr_reader :reason

      def initialize(reason)
        @reason = reason
        super
      end
    end

    # Label → candidate addresses, one read per instance; a refusal is cached too.
    def cluster_node_addresses
      unless defined?(@cluster_node_addresses)
        @cluster_node_address_refusal = nil
        begin
          @cluster_node_addresses = read_cluster_node_addresses
        rescue NodeAddressesUnreadable => e
          @cluster_node_addresses = {}
          @cluster_node_address_refusal = e.reason
        end
      end
      @cluster_node_addresses
    end

    # There is no Kerberos ticket for an IP address, so the node is dialed by its full
    # name: its own, or its short name with the domain of the endpoint.
    def kerberos_node_name(node)
      return node if node.include?('.')

      names = [endpoint_host_name]
      names += Array(client.local_host_names) if client.respond_to?(:local_host_names)
      full = names.compact.find { |name| name.include?('.') && !Fog::Hyperv::Utils::HostInput.ip_literal?(name) }
      return "#{node}.#{full.split('.', 2).last}" if full

      raise ForemanHyperv::OperationRefused.new(NODE_ADDRESS_REFUSAL, node: sanitize_text(node),
                                                                      reason: sanitize_text(_(NODE_ADDRESS_NO_DOMAIN)))
    end

    # An interface counts for placement traffic only when its network carries Role = 3.
    def discover_node_address(node_name)
      node = node_name.to_s.strip.downcase.delete_suffix('.')
      return kerberos_node_name(node) if kerberos_transport?

      # Forces the memoised read; the refusal, if any, rides its result.
      cluster_node_addresses
      if @cluster_node_address_refusal
        raise ForemanHyperv::OperationRefused.new(NODE_ADDRESS_REFUSAL,
                                                  node: sanitize_text(node), reason: @cluster_node_address_refusal)
      end

      seen = @cluster_node_addresses[node.split('.').first]
      if seen.nil?
        raise ForemanHyperv::OperationRefused.new(NODE_ADDRESS_REFUSAL,
                                                  node: sanitize_text(node),
                                                  reason: sanitize_text(_(NODE_ADDRESS_NO_ROWS)))
      end

      candidates, client_role = seen
      unless client_role
        raise ForemanHyperv::OperationRefused.new(NODE_ADDRESS_REFUSAL,
                                                  node: sanitize_text(node),
                                                  reason: sanitize_text(_(NODE_ADDRESS_NO_CLIENT_ROLE)))
      end

      if candidates.size > 1
        raise ForemanHyperv::OperationRefused.new(NODE_ADDRESS_REFUSAL,
                                                  node: sanitize_text(node),
                                                  reason: sanitize_text(
                                                    format(_(NODE_ADDRESS_AMBIGUOUS), candidates: candidates.join(', '))
                                                  ))
      end

      address = candidates.first
      unless plain_ipv4?(address)
        raise ForemanHyperv::OperationRefused.new(NODE_ADDRESS_REFUSAL,
                                                  node: sanitize_text(node),
                                                  reason: sanitize_text(
                                                    format(_(NODE_ADDRESS_NOT_IPV4), address: address)
                                                  ))
      end

      address
    end

    # A plain dotted-quad IPv4 address, and nothing the wire can also mean:
    # Resolv's anchored regex matches the strict shape only, so a CIDR string
    # ("192.0.2.1/24") or an out-of-range octet never composes.
    def plain_ipv4?(address)
      Resolv::IPv4::Regex.match?(address.to_s)
    end

    # Refuse-don't-guess: silence, undecodable JSON, a missing cluster witness and an
    # interface-less answer each refuse. Returns label → [addresses, saw-role?].
    def read_cluster_node_addresses
      # The cache stores only a VALIDATED answer: a transient empty or truncated
      # reply must not poison the key for the full TTL — a failed read caches
      # nothing, and the next call reads live (the cluster listing validates
      # inside its cache block for the same reason).
      scoped_cache(node_addresses_cache_key) { validated_cluster_address_rows }
    end

    # Reads the addresses and refuses in this order. Every refusal leaves the cache block, so
    # nothing unchecked is stored.
    # rubocop:disable-next Metrics/MethodLength
    def validated_cluster_address_rows
      reply =
        begin
          client.run_cmd(cluster_node_address_script, _skip_json: true).stdout.to_s.strip
        rescue StandardError => e
          raise NodeAddressesUnreadable,
                sanitize_text(format(_('the cluster address read did not answer (%{error}).'), error: e.class))
        end
      parsed =
        begin
          Fog::JSON.decode(reply)
        rescue StandardError
          raise NodeAddressesUnreadable, sanitize_text(_('the cluster address read answered no decodable JSON.'))
        end
      unless parsed.is_a?(Hash)
        raise NodeAddressesUnreadable, sanitize_text(_('the cluster address read answered no decodable JSON.'))
      end

      if parsed['clusterName'].to_s.strip.empty?
        raise NodeAddressesUnreadable,
              sanitize_text(_('the answer names no answering cluster, so its interface list proves nothing.'))
      end

      rows = case parsed['interfaces']
             when Array then parsed['interfaces']
             when Hash then [parsed['interfaces']]
             else []
             end
      if rows.empty?
        raise NodeAddressesUnreadable,
              sanitize_text(
                format(_('%{cluster} answered with no cluster network interfaces at all — a cluster ' \
                         'that answers and names no interface is a contradiction, not an empty directory.'),
                       cluster: parsed['clusterName'])
              )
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
  end
end
