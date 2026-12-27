# frozen_string_literal: true

module ForemanHyperv
  # The address of a node as its cluster gives it: the client-role interface of the node, or the
  # node's full name with Kerberos. Anything unclear refuses; nothing is guessed.
  class ClusterNodeDirectory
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

    # One shell, one JSON answer: the answering cluster is witnessed FIRST, both legs
    # wrapped in @ (PowerShell collapses empty pipelines and one-element answers), the
    # Role joined server-side as strings, no early-terminating Select-Object, and the
    # preference change kept inside a scriptblock invocation.
    ADDRESS_SCRIPT = <<~SCRIPT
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

    # Carries the translated reason to the place that raises. Foreman::Exception#message adds a
    # code and a class name, which must not appear inside another message.
    class NodeAddressesUnreadable < StandardError
      attr_reader :reason

      def initialize(reason)
        @reason = reason
        super
      end
    end

    def initialize(compute_resource)
      @resource = compute_resource
    end

    # An interface counts only when its network carries Role = 3.
    def address(node_name)
      node = NodeMap.normalize_key(node_name)
      return kerberos_node_name(node) if resource.kerberos_transport?

      known = addresses
      refuse!(node, @refusal) if @refusal

      candidates, client_role = known[node.split('.').first]
      refuse!(node, clean(_(NODE_ADDRESS_NO_ROWS))) if candidates.nil?
      refuse!(node, clean(_(NODE_ADDRESS_NO_CLIENT_ROLE))) unless client_role
      refuse!(node, clean(format(_(NODE_ADDRESS_AMBIGUOUS), candidates: candidates.join(', ')))) if candidates.size > 1

      found = candidates.first
      refuse!(node, clean(format(_(NODE_ADDRESS_NOT_IPV4), address: found))) unless NodeMap.plain_ipv4?(found)
      found
    end

    private

    attr_reader :resource

    def clean(text)
      ForemanHyperv::Text.sanitize(text)
    end

    def refuse!(node, reason)
      raise ForemanHyperv::OperationRefused.new(NODE_ADDRESS_REFUSAL, node: clean(node), reason: reason)
    end

    # There is no Kerberos ticket for an IP address, so the node is dialed by its full
    # name: its own, or its short name with the domain of the endpoint.
    def kerberos_node_name(node)
      return node if node.include?('.')

      names = [resource.endpoint_host_name]
      names += Array(resource.client.local_host_names) if resource.client.respond_to?(:local_host_names)
      full = names.compact.find { |name| name.include?('.') && !Fog::Hyperv::Utils::HostInput.ip_literal?(name) }
      return "#{node}.#{full.split('.', 2).last}" if full

      refuse!(node, clean(_(NODE_ADDRESS_NO_DOMAIN)))
    end

    # Label → candidate addresses, one read per instance; a refusal is cached too.
    def addresses
      unless defined?(@addresses)
        @refusal = nil
        begin
          @addresses = read_addresses
        rescue NodeAddressesUnreadable => e
          @addresses = {}
          @refusal = e.reason
        end
      end
      @addresses
    end

    # Nothing unchecked is stored: every refusal leaves the block before the cache writes.
    # Foreman's cache runs the block with the resource as self, so the method is bound first.
    def read_addresses
      read = method(:validated_rows)
      resource.cached_node_addresses { read.call }
    end

    # rubocop:disable-next Metrics/MethodLength
    def validated_rows
      reply =
        begin
          resource.client.run_cmd(ADDRESS_SCRIPT, _skip_json: true).stdout.to_s.strip
        rescue StandardError => e
          raise NodeAddressesUnreadable,
                clean(format(_('the cluster address read did not answer (%{error}).'), error: e.class))
        end
      parsed =
        begin
          Fog::JSON.decode(reply)
        rescue StandardError
          raise NodeAddressesUnreadable, clean(_('the cluster address read answered no decodable JSON.'))
        end
      unless parsed.is_a?(Hash)
        raise NodeAddressesUnreadable, clean(_('the cluster address read answered no decodable JSON.'))
      end

      if parsed['clusterName'].to_s.strip.empty?
        raise NodeAddressesUnreadable,
              clean(_('the answer names no answering cluster, so its interface list proves nothing.'))
      end

      rows = case parsed['interfaces']
             when Array then parsed['interfaces']
             when Hash then [parsed['interfaces']]
             else []
             end
      if rows.empty?
        raise NodeAddressesUnreadable,
              clean(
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
