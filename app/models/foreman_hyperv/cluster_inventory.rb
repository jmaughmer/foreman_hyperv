# frozen_string_literal: true

module ForemanHyperv
  # What the endpoint says exists: clusters, nodes, shared volumes, the
  # hypervisor's own limits, and the cache that keeps a WAN page from re-asking
  # on every partial render. Every answer here is the endpoint's: a cluster is
  # what the listing named, a node is what Get-ClusterNode named, a volume is
  # what the shared-volume listing named. Cache keys carry the resource's own
  # scope, and a read that flaps retries once and then says nothing — where
  # nothing is never rendered as empty. Included into ForemanHyperv::Hyperv.
  module ClusterInventory
    # How long this resource's listings are held. Core's three hours suits a
    # stand-alone host; a cluster has no such quiet — nodes join, drain and
    # stop answering without touching the Foreman record — so five minutes puts
    # a joined node into the next page load.
    CLUSTER_CACHE_EXPIRY = 5.minutes

    # The cluster listing rides the read-retry doctrine of the role listing:
    # two asks a pause apart; a read that raises through both is failed, never empty.
    CLUSTER_LISTING_READ_ATTEMPTS = 2

    # TODO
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
    # The public name of the listing. NOT #hosts: core owns that name for the
    # Foreman machines built on this resource, and this plugin shadowing it
    # with the hypervisor inventory took core's relation away from every
    # caller that reached a Hyper-V compute resource.
    alias hypervisors available_hypervisors

    # The public accessor the VM form and the API use. Routed through
    # cluster_named, which compares a cached listing in Ruby: fog's
    # clusters.get(name) interpolated the name into a Get-Cluster filter. A
    # name that is not a member answers nil, where it used to raise and error
    # the page.
    def cluster(name)
      cluster_named(name)
    end

    # The computers the machine form offers its Computer Name select between.
    # The named cluster is listed through cluster_backed_hosts — the resilient
    # per-node listing — NOT through fog's Cluster#hosts, which takes the whole
    # listing down with the first node its client refuses. With no cluster
    # named the resource's own cached listing answers.
    def form_computers(cluster_name = nil)
      cluster = cluster_named(cluster_name)
      return hypervisors if cluster.nil?

      cluster_backed_hosts(cluster)
    end

    # internal control flow: the cache block's way of telling core's
    # ComputeResourceCache "this answer came from a FAILED read — write
    # nothing" (core's write runs only on a block that RETURNED). It never
    # crosses a public boundary: #clusters rescues it and answers the degraded listing.
    class ClustersUnread < StandardError; end

    # The cluster listing every reader is served from. A listing that could not
    # be read answers the page with the same empty, but NOTHING IS CACHED: the
    # failed read raises the sentinel through core's cache, whose write then
    # never runs. What reaches the cache is only an answer allowed to live out
    # the duration: a real listing, an honest empty, or the [] of a CONFIRMED
    # stand-alone verdict — a gate memo from a RAISE caches nothing.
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

    # Mirror available_networks above: core renders the clusters endpoint from
    # vSphere flavoured fields the Hyper-V cluster model does not have.
    ApiCluster = Struct.new(:name, :id, :full_path, :datacenter, :num_host)

    def available_clusters
      clusters.map do |cluster|
        ApiCluster.new(cluster.name, cluster.id, nil, nil, cluster_node_count(cluster))
      end
    end

    def hypervisor
      client.hosts.new(
        cache.cache(hypervisor_cache_key) do
          client.hosts.first.attributes
        end
      )
    end

    def associated_host(vm)
      associate_by('mac', vm.network_adapters.map(&:mac))
    end

    def available_storage_domains(cluster_id = nil)
      return [] if cluster_id.blank?

      # Looked up in the cached cluster list rather than asked for by name: on a host
      # with no cluster, asking fog for one raises, and a stale cluster id in a URL is
      # not a reason to find out whether it does.
      cluster = clusters.detect { |c| c.id == cluster_id || c.name == cluster_id }
      placement_storage_domains(cluster).first
    end

    # The deprecated /available_storage_domains/:name route asks for one by name with
    # no cluster named to look in, so it looks in all of them.
    def storage_domain(name)
      clusters.flat_map { |cluster| available_storage_domains(cluster.id) }
              .detect { |domain| domain.id == name || domain.name == name }
    end

    # The cluster an endpoint belongs to, or nil for a stand-alone host (and a
    # fog too old to have read a node list — the same nothing). PUBLIC by view
    # contract: the VM form's volume partial reads it on the resource;
    # test/models/hyperv_available_storage_domains_test.rb pins that set.
    def endpoint_cluster
      return nil unless client.respond_to?(:supports_clusters?) && client.respond_to?(:cluster_nodes)
      return nil unless client.supports_clusters?

      clusters.first
    rescue StandardError
      nil
    end

    # The cluster's node names, sorted for the edit form's options.
    # A list that cannot be read answers nil — the control offers nothing
    # rather than a guess, and the page does not die (the listing's own node
    # read degrades the same way).
    def cluster_node_names
      nodes = Array(client.cluster_nodes).map { |node| node.name.to_s.strip }.reject(&:empty?).sort
      nodes.presence
    rescue StandardError => e
      Rails.logger.warn "Hyper-V cluster node list for #{name} could not be read: " \
                        "#{e.class}: #{e.message.to_s.lines.first.to_s.strip}"
      nil
    end

    private

    # The cluster listing as a TRI-STATE: [] is a VERDICT — a CONFIRMED
    # stand-alone endpoint or a cluster endpoint that honestly lists nothing —
    # and nil is "the read failed". The gate IS the confirmed, memoized
    # cluster_endpoint? built a few calls up: no extra dial, one flap cannot
    # write [] as a verdict, and a raise answers nil and stays out of the cache.
    def _clusters
      return nil if @cluster_probe_raised
      return [] unless cluster_endpoint?

      read_cluster_listing
    rescue StandardError => e
      Rails.logger.warn "The cluster listing for #{name} could not be read " \
                        "(#{e.class}: #{e.message.to_s.lines.first.to_s.strip}); answering empty without caching"
      nil
    end

    # The listing retried once after the flap pause — 's read-retry
    # doctrine for the same transport. A raise through the retry re-raises
    # the original into _clusters, whose rescue turns it into the
    # do-not-cache answer.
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

    # The hosts a placement choice is made between: the endpoint on its own, or
    # every node of the cluster. Get-VMHost answers for the machine it ran on
    # only, so a cluster's other nodes come from the node list and each node's
    # own client (client_for_node). A node that cannot be reached stays in the
    # list with only its name: one node down is a thing to report.
    def cluster_backed_hosts(cluster = nil)
      return client.hosts.all unless cluster

      cached_cluster_nodes(cluster).each_with_object([]) do |node, hosts|
        hosts << begin
          client_for_node(node.name).hosts.first
        rescue StandardError => e
          Rails.logger.warn "Hyper-V node #{node.name} is in cluster #{cluster.name} " \
                            "but not reachable over WinRM: #{e.message.lines.first}"
          node_only = client.hosts.new(name: node.name)
          # A node that answers the cluster but not WinRM is where the plugin learns
          # a node has gone quiet, so its cached switches go with it: a list read
          # through an outage is a placement guess, and nowhere else can the outage
          # be noticed.
          invalidate_hyperv_cache(switches_cache_key(node_only))
          node_only
        end
      end
    end

    # Non-blocking pop, the same rule as ClusterNodeServers#pop_drain:
    # ThreadError means drained for good, because every source is queued
    # before the first worker starts.
    def pop_drain(queue)
      queue.pop(true)
    rescue ThreadError
      nil
    end

    # A host still bound to the shared endpoint client is the node_only
    # fallback for a node answering the cluster but not WinRM: two of them may
    # not ride the one shared client at once, so compose each its own fresh
    # endpoint client, ON THIS THREAD, before queueing; the same name keeps the
    # same switches cache key.
    def own_client_host(host)
      return host unless host.respond_to?(:service) && host.service.equal?(client)

      fresh_endpoint_client.hosts.new(name: host.name)
    end

    # vSphere's clusters endpoint reports a size as a node count; for Hyper-V that is
    # Get-ClusterNode's list. Nil when fog cannot read it, because zero reads as an
    # empty cluster, which is a different claim from an unreadable one.
    def cluster_node_count(cluster)
      return nil unless cluster.respond_to?(:nodes)

      cached_cluster_nodes(cluster).count
    rescue StandardError
      nil
    end

    # Core's cache object, built with the lifetime this endpoint deserves. The
    # cluster question is asked of fog, not of the listings: reading them would
    # ask the cache object still being built. The answer is the gate's CONFIRMED
    # one; a probe that RAISED leaves that instance caching nothing.
    def cache
      @cache ||= if (ttl = hyperv_cache_ttl_seconds)
                   ComputeResourceCache.new(self, cache_duration: ttl.seconds)
                 elsif cluster_endpoint?
                   ComputeResourceCache.new(self, cache_duration: CLUSTER_CACHE_EXPIRY)
                 else
                   ComputeResourceCache.new(self)
                 end
    end

    # Which shape the cached listings hold: stand-alone answers or a named
    # cluster's. A cluster forming flushes nothing, so the keys carry the shape
    # and a node-listing resource is never served its old stand-alone answer.
    # Parameterised for cache stores whose keys take no spaces.
    def hyperv_cache_scope
      cluster = endpoint_cluster
      return 'standalone' if cluster.nil?

      cluster.name.to_s.parameterize.presence || 'cluster'
    end

    def hypervisors_cache_key
      :"#{hyperv_cache_scope}-hypervisors"
    end

    def hypervisor_cache_key
      :"#{hyperv_cache_scope}-hypervisor"
    end

    def switches_cache_key(host)
      :"#{host.name.to_s.parameterize.presence || host.name}-switches"
    end

    # The per-cluster reads the pages and the placement path make over and
    # over — node list, shared-volume list, the cluster's own address answer —
    # ride the same scoped, TTL'd cache. Each caches fog attributes or the raw
    # JSON answer, never live models, so no stale model is shared between requests.
    def cluster_nodes_cache_key(cluster)
      :"#{hyperv_cache_scope}-cluster-nodes-#{cluster.name.to_s.parameterize.presence || 'cluster'}"
    end

    def shared_volumes_cache_key(cluster)
      :"#{hyperv_cache_scope}-shared-volumes-#{cluster.name.to_s.parameterize.presence || 'cluster'}"
    end

    def node_addresses_cache_key
      :"#{hyperv_cache_scope}-node-addresses"
    end

    # The node list for one TTL: Get-ClusterNode runs once, and later renders
    # and placement checks load the cached attributes onto a fresh collection
    # (load asks the wire for nothing). A collection that cannot re-load —
    # anything but fog's own — passes through uncached rather than lying.
    def cached_cluster_nodes(cluster)
      nodes = cluster.nodes
      return nodes unless nodes.respond_to?(:load) && nodes.respond_to?(:all)

      nodes.load(
        cache.cache(cluster_nodes_cache_key(cluster)) do
          nodes.all.map(&:attributes)
        end
      )
    end

    # The shared volumes for one TTL, by the same rule.
    def cached_shared_volumes(cluster)
      volumes = cluster.shared_volumes
      return volumes unless volumes.respond_to?(:load) && volumes.respond_to?(:all)

      volumes.load(
        cache.cache(shared_volumes_cache_key(cluster)) do
          volumes.all.map(&:attributes)
        end
      )
    end

    # Drops a cached answer that has been shown wrong, so the next read asks the host
    # again rather than repeating a stale answer until core's expiry — or until someone
    # notices and saves the resource, which is the other way core's cache scope rolls.
    def invalidate_hyperv_cache(*keys)
      keys.compact.uniq.each do |key|
        Rails.logger.info "Dropping the cached Hyper-V answer for #{key} on #{name}"
        cache.delete(key)
      end
    end

    # The node list is the cached answer the cluster can prove wrong: a role is
    # owned by a node of this cluster by definition, so an owner the list does
    # not name means an unknown node. The names come from the cache alone; the
    # hypervisor key is untouched.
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
