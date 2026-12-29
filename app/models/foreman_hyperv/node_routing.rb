# frozen_string_literal: true

module ForemanHyperv
  # How to reach a node: which name or address to use, and with which client. The caller gives the
  # rungs, or takes ORDER, where the operator's line wins:
  #   :endpoint   the node is the one the compute resource itself connects to
  #   :override   the operator's NODE = host[:port] line
  #   :discovery  the address the cluster or the SCVMM fabric gives; refuses when there is none
  class NodeRouting
    ORDER = %i[override endpoint discovery].freeze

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

    NODE_KERBEROS_IP_REFUSAL =
      N_('Refusing to reach %{endpoint} with Kerberos: an IP address has no ' \
         'Kerberos service principal. Use a full node name in ' \
         'hyperv_node_overrides or the compute resource URL. No node operation ' \
         'was attempted.')

    # The client and the URL are made only when they are asked for: the console needs an address,
    # and a client costs a connection.
    class Route
      attr_reader :node, :rung, :identity_host, :port

      def initialize(routing, node, rung, identity_host, port = nil)
        @routing = routing
        @node = node
        @rung = rung
        @identity_host = identity_host
        @port = port
      end

      def client
        @client ||= @routing.client_for(self)
      end

      def endpoint
        @routing.compose(identity_host, port)
      end
    end

    def initialize(compute_resource)
      @resource = compute_resource
    end

    # The first rung that has an answer, or nil when none has.
    def resolve(node, order: ORDER)
      order.each do |rung|
        route = send(:"#{rung}_route", node)
        return route if route
      end
      nil
    end

    def client_for(route)
      route.rung == :endpoint ? resource.client : resource.client_for_node(route.node)
    end

    # The URL of a node: the scheme and port of the resource around the node's own name or address,
    # then the transport checks.
    def compose(identity_host, identity_port)
      base = begin
        URI.parse(resource.url.to_s)
      rescue URI::Error
        nil
      end
      composed = format('%{scheme}://%{host}:%{port}/wsman',
                        scheme: base&.scheme,
                        host: identity_host,
                        port: identity_port || base&.port)
      if resource.kerberos_transport? && Fog::Hyperv::Utils::HostInput.ip_literal?(identity_host)
        raise ForemanHyperv::OperationRefused.new(
          NODE_KERBEROS_IP_REFUSAL, endpoint: clean(composed)
        )
      end

      case base&.scheme
      when 'http'
        composed
      when 'https'
        # The opt-out composes https for ANY identity; it is about trust, not garbage URLs.
        unless resource.hyperv_ssl_verify == false
          if NodeMap.plain_ipv4?(identity_host)
            raise ForemanHyperv::OperationRefused.new(NODE_TLS_IP_REFUSAL, endpoint: clean(composed))
          end

          if resource.hyperv_ca_trust_path.blank?
            raise ForemanHyperv::OperationRefused.new(NODE_TLS_TRUST_REFUSAL, endpoint: clean(composed))
          end
        end

        composed
      else
        raise ForemanHyperv::OperationRefused.new(NODE_ENDPOINT_REFUSAL, endpoint: clean(composed))
      end
    end

    private

    attr_reader :resource

    def clean(text)
      ForemanHyperv::Text.sanitize(text)
    end

    def endpoint_route(node)
      return if resource.endpoint_host_name.blank? || !resource.endpoint_serves_node?(node)

      Route.new(self, node, :endpoint, resource.endpoint_host_name)
    end

    def override_route(node)
      override = NodeMap.lookup(NodeMap.parse(resource.hyperv_node_overrides), node,
                                short_label_fallback: true)
      Route.new(self, node, :override, *Fog::Hyperv::Utils::HostInput.split_host_port(override)) if override
    end

    def discovery_route(node)
      Route.new(self, node, :discovery, discovered_address(node))
    end

    def discovered_address(node)
      directory = resource.scvmm_management? ? ScvmmNodeDirectory.new(resource) : cluster_directory
      directory.address(node)
    end

    # Kept, because it reads the cluster once.
    def cluster_directory
      @cluster_directory ||= ClusterNodeDirectory.new(resource)
    end
  end
end
