# frozen_string_literal: true

module ForemanHyperv
  # The clients of the nodes, one per node, and whether a node is the endpoint itself. NodeRouting
  # says where a node is reached.
  module NodeAddressing
    ROUTED_CONFIG_ROOT_REFUSAL =
      N_('Refusing to create the virtual machine on the routed node ' \
         '%{node}: the node answers no virtual machine config root, and the ' \
         'compute resource’s endpoint answers a different machine’s root — a ' \
         'guessed root lands the config files on one machine’s local disk, off ' \
         'the node that owns the machine. Nothing was asked of the host and ' \
         'nothing was created.')

    def node_routing
      @node_routing ||= ForemanHyperv::NodeRouting.new(self)
    end

    # One client for each address, because a node can be asked for by its short and by its full
    # name. With hyperv_keep_session on, the clients come from the pool.
    def client_for_node(node_name)
      endpoint = (@node_endpoints ||= {})[NodeMap.normalize_key(node_name)] ||=
        node_routing.resolve(node_name, order: %i[override discovery]).endpoint
      cached = (@node_clients ||= {})[endpoint]
      return cached if cached && node_client_reusable?(cached)

      key = session_pool_key(endpoint)
      pooled = ForemanHyperv::ClientPool.checkout(key) { Fog::Compute.new(fog_client_options(endpoint)) }
      @node_clients[endpoint] = ForemanHyperv::ClientRegistry.track(pooled, pool_key: key)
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
                                  (!NodeMap.plain_ipv4?(endpoint) && asked == endpoint.split('.').first))

      return false if cluster_endpoint?

      # An empty answer is not remembered, so the next call asks again.
      @endpoint_self_names ||= begin
        names = Array(client.local_host_names).map { |n| n.to_s.strip.downcase.delete_suffix('.') }.reject(&:empty?)
        names.freeze if names.any?
      end
      @endpoint_self_names ? @endpoint_self_names.include?(asked) : false
    end

    private

    # The executor closes the clients of a finished worker, and this cache can still hold them.
    def node_client_reusable?(client)
      client.reusable?
    rescue StandardError
      false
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
  end
end
