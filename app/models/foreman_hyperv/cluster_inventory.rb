# frozen_string_literal: true

module ForemanHyperv
  # What the endpoint says exists: clusters, nodes, shared volumes, the
  # hypervisor's own limits, and the cache that keeps a WAN page from re-asking.
  # Cache keys carry the resource's own scope; a read that flaps retries once and
  # then says nothing — where nothing is never rendered as empty.
  module ClusterInventory
    # Nodes join, drain and stop answering without touching the Foreman record.
    CLUSTER_CACHE_EXPIRY = 5.minutes

    # Two asks a pause apart; a read that raises through both is failed, not empty.
    CLUSTER_LISTING_READ_ATTEMPTS = 2

    def max_cpu_count(host = nil)
      (host || hypervisor).logical_processor_count
    end

    def max_memory(host = nil)
      (host || hypervisor).memory_capacity
    end

    def available_hypervisors
      client.hosts.load(
        cache.cache(hypervisors_cache_key) do
          cluster_backed_hosts(endpoint_cluster).map(&:attributes)
        end
      )
    end
    # NOT #hosts: core owns that name for the Foreman machines on this resource.
    alias hypervisors available_hypervisors

    # Routed through cluster_named: a name that is not a member answers nil.
    def cluster(name)
      cluster_named(name)
    end

    def form_computers(cluster_name = nil)
      cluster = cluster_named(cluster_name)
      return hypervisors if cluster.nil?

      cluster_backed_hosts(cluster)
    end

    # Internal control flow: tells the cache "this answer came from a FAILED
    # read — write nothing". Never crosses a public boundary.
    class ClustersUnread < StandardError; end

    # A failed read answers an empty listing but caches NOTHING; only an answer
    # allowed to live out the duration reaches the cache.
    def clusters
      client.clusters.load(
        cache.cache(:clusters) do
          listed = _clusters
          raise ClustersUnread if listed.nil?

          listed.map(&:attributes)
        end
      )
    rescue ClustersUnread
      client.clusters.load([])
    end

    # Core renders the clusters endpoint from vSphere flavoured fields the
    # Hyper-V cluster model does not have.
    ApiCluster = Struct.new(:name, :id, :full_path, :datacenter, :num_host)

    def available_clusters
      clusters.map do |cluster|
        ApiCluster.new(cluster.name, cluster.id, nil, nil, cluster_node_count(cluster))
      end
    end

    def hypervisor
      client.hosts.new(hypervisor_attributes || {})
    end

    # The hypervisor's own report, shared across renders for the cache life;
    # nil (no report) is never cached.
    def hypervisor_attributes
      cache.cache(hypervisor_cache_key) { client.hosts.first&.attributes }
    end

    def associated_host(vm)
      associate_by('mac', vm.network_adapters.map(&:mac))
    end

    def available_storage_domains(cluster_id = nil)
      return [] if cluster_id.blank?

      cluster = clusters.detect { |c| c.id == cluster_id || c.name == cluster_id }
      placement_storage_domains(cluster).first
    end

    # The deprecated route names no cluster, so it looks in all of them.
    def storage_domain(name)
      clusters.flat_map { |cluster| available_storage_domains(cluster.id) }
              .detect { |domain| domain.id == name || domain.name == name }
    end

    # The cluster an endpoint belongs to, or nil for a stand-alone host. The
    # vocabulary check is the gate: a fog without the cluster reads cannot
    # answer, and the one supports_clusters? here is fog's own memoized probe,
    # not a fresh dial.
    def endpoint_cluster
      return nil unless client.respond_to?(:supports_clusters?) && client.respond_to?(:cluster_nodes)
      return nil unless client.supports_clusters?

      clusters.first
    rescue StandardError
      nil
    end

    # A list that cannot be read answers nil: no guess, no dead page.
    def cluster_node_names
      nodes = Array(client.cluster_nodes).map { |node| node.name.to_s.strip }.reject(&:empty?).sort
      nodes.presence
    rescue StandardError => e
      Rails.logger.warn "Hyper-V cluster node list for #{name} could not be read: " \
                        "#{e.class}: #{e.message.to_s.lines.first.to_s.strip}"
      nil
    end

    private

    # TRI-STATE: [] is a CONFIRMED VERDICT, nil is "the read failed"; a raise
    # answers nil and stays out of the cache.
    def _clusters
      return nil if @cluster_probe_raised
      return [] unless cluster_endpoint?

      read_cluster_listing
    rescue StandardError => e
      Rails.logger.warn "The cluster listing for #{name} could not be read " \
                        "(#{e.class}: #{e.message.to_s.lines.first.to_s.strip}); answering empty without caching"
      nil
    end

    def read_cluster_listing
      (1..CLUSTER_LISTING_READ_ATTEMPTS).each do |attempt|
        return client.clusters.all
      rescue StandardError
        raise if attempt >= CLUSTER_LISTING_READ_ATTEMPTS

        flap_pause
      end
    end

    def cluster_named(identifier)
      return nil if identifier.blank?

      clusters.detect { |cluster| cluster.id == identifier || cluster.name == identifier }
    end

    # Each node through its own node client; an unreachable node stays in the
    # list with only its name.
    def cluster_backed_hosts(cluster = nil)
      return client.hosts.all unless cluster

      nodes = cached_cluster_nodes(cluster)
      answers = read_node_hosts(nodes, cluster)
      nodes.each_with_index.map do |node, index|
        host = answers[index]
        next host if host

        node_only = client.hosts.new(name: node.name)
        # A switch list read through an outage is a placement guess.
        invalidate_hyperv_cache(switches_cache_key(node_only))
        node_only
      end
    end

    # The per-node Get-VMHost reports ride the inventory cache and the switch
    # listing's bounded fan out: the machine form re-renders constantly, and a
    # serialized cold shell per node outran the 60 s proxy budget. A cold read
    # hands over the node client's own host object — fog binds it to that
    # client, which is what routes every later read through the node. The
    # cached attributes rebuild rides the SAME per-node client for the same
    # reason; only a failed read costs the node its row's detail.
    def read_node_hosts(nodes, cluster)
      answers = Array.new(nodes.size)
      queue = Queue.new
      nodes.each_with_index do |node, index|
        # The dial happens on this thread so the request's client registry
        # owns the client even when a worker reads through it.
        queue << [index, node, dial_node_client(node)]
      end
      workers = [nodes.size, ClusterNodeServers::MAX_CONCURRENT_NODE_READS].min.times.map do
        Thread.new do
          Rails.application.executor.wrap do
            until (item = pop_drain(queue)).nil?
              index, node, node_client = item
              answers[index] = node_host(node, node_client, cluster)
            end
          end
        end
      end
      workers.each(&:join)
      answers
    end

    def dial_node_client(node)
      client_for_node(node.name)
    rescue StandardError
      nil # the reader retries once and reports the failure
    end

    def node_host(node, node_client, cluster)
      host = nil
      attributes = cache.cache(node_hosts_cache_key(node.name)) do
        host = (node_client || client_for_node(node.name)).hosts.first
        host.respond_to?(:attributes) ? host.attributes : nil
      end
      host || rebuild_node_host(node, node_client, attributes)
    rescue StandardError => e
      Rails.logger.warn "Hyper-V node #{node.name} is in cluster #{cluster.name} " \
                        "but not reachable over WinRM: #{e.message.lines.first}"
      nil
    end

    def rebuild_node_host(node, node_client, attributes)
      return nil if attributes.nil?

      (node_client || client_for_node(node.name)).hosts.new(**attributes)
    end

    def node_hosts_cache_key(node_name)
      :"node-hosts-#{node_name.to_s.parameterize.presence || node_name}"
    end

    # Delegator for callers reached through Hyperv; the drain lives in QueueDrain.
    def pop_drain(queue)
      ForemanHyperv::QueueDrain.pop(queue)
    end

    # Two threads may not queue on the one shared client, so compose a fresh one.
    def own_client_host(host)
      return host unless host.respond_to?(:service) && host.service.equal?(client)

      fresh_endpoint_client.hosts.new(name: host.name)
    end

    # Nil when unreadable: zero is a different claim from unreadable.
    def cluster_node_count(cluster)
      cached_cluster_nodes(cluster).count
    rescue StandardError
      nil
    end

    def cache
      @cache ||= if (ttl = hyperv_cache_ttl_seconds)
                   ComputeResourceCache.new(self, cache_duration: ttl.seconds)
                 elsif cluster_endpoint?
                   ComputeResourceCache.new(self, cache_duration: CLUSTER_CACHE_EXPIRY)
                 else
                   ComputeResourceCache.new(self)
                 end
    end

    # The listings' shape rides in the keys, so a node-listing resource is never
    # served its old stand-alone answer.
    def hyperv_cache_scope
      cluster = endpoint_cluster
      return 'standalone' if cluster.nil?

      cluster.name.to_s.parameterize.presence || 'cluster'
    end

    def hypervisors_cache_key
      :"#{hyperv_cache_scope}-hypervisors"
    end

    def hypervisor_cache_key
      # url|user|password fingerprint: an edit that moves the credentials the
      # proof depends on reads live, an untouched render rides the cache.
      credentials = Digest::SHA256.hexdigest("#{url}|#{user}|#{password}")[0, 10]
      :"#{hyperv_cache_scope}-hypervisor-#{credentials}"
    end

    def switches_cache_key(host)
      :"#{host.name.to_s.parameterize.presence || host.name}-switches"
    end

    def cluster_nodes_cache_key(cluster)
      :"#{hyperv_cache_scope}-cluster-nodes-#{cluster.name.to_s.parameterize.presence || 'cluster'}"
    end

    def shared_volumes_cache_key(cluster)
      :"#{hyperv_cache_scope}-shared-volumes-#{cluster.name.to_s.parameterize.presence || 'cluster'}"
    end

    def node_addresses_cache_key
      :"#{hyperv_cache_scope}-node-addresses"
    end

    # The read runs once per TTL and later calls load cached attributes onto a
    # fresh collection; a collection that cannot re-load passes through uncached.
    def cached_cluster_nodes(cluster)
      nodes = cluster.nodes
      return nodes unless nodes.respond_to?(:load) && nodes.respond_to?(:all)

      nodes.load(
        cache.cache(cluster_nodes_cache_key(cluster)) do
          nodes.all.map(&:attributes)
        end
      )
    end

    def cached_shared_volumes(cluster)
      volumes = cluster.shared_volumes
      return volumes unless volumes.respond_to?(:load) && volumes.respond_to?(:all)

      volumes.load(
        cache.cache(shared_volumes_cache_key(cluster)) do
          volumes.all.map(&:attributes)
        end
      )
    end

    # Drops a cached answer that has been shown wrong.
    def invalidate_hyperv_cache(*keys)
      keys.compact.uniq.each do |key|
        Rails.logger.info "Dropping the cached Hyper-V answer for #{key} on #{name}"
        cache.delete(key)
      end
    end

    # An owner the cached node list does not name means an unknown node.
    def drop_hypervisor_list_unless_named(node_name)
      return if node_name.blank?

      key = hypervisors_cache_key
      cached = cache.read(key)
      return if cached.blank?

      names = Array(cached).map { |attrs| attrs[:name] || attrs['name'] }.compact.map(&:downcase)
      invalidate_hyperv_cache(key) unless names.include?(node_name.to_s.downcase)
    rescue StandardError => e
      Rails.logger.warn "The cached Hyper-V node list for #{name} could not be inspected: #{e.message.lines.first}"
    end
  end
end
