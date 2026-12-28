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

    # A SEPARATE Fog::Compute per node; one instance per node. Pooled under
    # the node's own endpoint URL when hyperv_keep_session is on (the pool is
    # inert while the setting is off).
    def client_for_node(node_name)
      @node_clients ||= {}
      normalized = node_name.to_s.strip.downcase.delete_suffix('.')
      cached = @node_clients[normalized]
      return cached if cached && node_client_reusable?(cached)

      endpoint = node_routing.resolve(node_name, order: %i[override discovery]).endpoint
      key = session_pool_key(endpoint)
      pooled = ForemanHyperv::ClientPool.checkout(key) { Fog::Compute.new(fog_client_options(endpoint)) }
      @node_clients[normalized] = ForemanHyperv::ClientRegistry.track(pooled, pool_key: key)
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
