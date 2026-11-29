# frozen_string_literal: true

module ForemanHyperv
  # What the endpoint says exists: clusters, their nodes, their shared volumes,
  # the hypervisor's own limits, and the cache that keeps a WAN page from re-asking
  # on every partial render.
  #
  # Each answer here is the endpoint's, not one inferred from a name: a cluster is
  # what the listing named, a node is what Get-ClusterNode named, a volume is what
  # the cluster's own shared-volume listing named. The cache keys carry the
  # resource's own scope so two resources never answer for each other, and a read
  # that flaps — the cluster service answering mid-transition — retries once and
  # then says nothing, where nothing is never rendered as empty.
  #
  # Included into ForemanHyperv::Hyperv. The listings the forms and the API call
  # are public; the raw reads, the fan-out helpers and the cache plumbing stay
  # private on the model.
  module ClusterInventory

    # The cluster listing rides the same read-retry doctrine as the
    # role listing: two asks a pause apart, and a read that raises
    # through both is reported as failed, never as empty.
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
    # clusters.get(name) interpolated the name into a Get-Cluster filter, so
    # this was the one public method a view-permission parameter could push
    # into the builder by itself. A name that is not a member now answers nil
    # — the form falls back to the resource's own hypervisor listing — where
    # it used to raise Fog::Errors::NotFound and error the page.
    def cluster(name)
      cluster_named(name)
    end

    # The computers the machine form offers its Computer Name select between
    #. The named cluster is listed through cluster_backed_hosts — the
    # resilient per-node listing — and NOT through fog's Cluster#hosts, which
    # dials every node through this resource's own client and takes the whole
    # listing down with the first node that client refuses (every
    # non-endpoint node, under exact_host_connection). With no cluster named
    # the resource's own listing answers, endpoint cluster included, already
    # cached.
    def form_computers(cluster_name = nil)
      cluster = cluster_named(cluster_name)
      return hypervisors if cluster.nil?

      cluster_backed_hosts(cluster)
    end

    # internal control flow: the cache block's way of telling core's
    # ComputeResourceCache#cache "this answer came from a FAILED read — write
    # nothing" (core's write runs only on a block that RETURNED — a raising
    # block leaves the store untouched). It never crosses a public boundary:
    # #clusters rescues it and answers the degraded listing itself.
    class CLUSTERS_UNREAD < StandardError; end

    # The cluster listing every reader is served from — the form and the
    # API through cluster and available_clusters, endpoint_cluster and
    # storage_roots directly. (measured): a listing that could not
    # be read answers the page with the same empty it answers today, but
    # NOTHING IS CACHED — the failed read raises the sentinel through core's
    # cache (whose write then never runs, so the store keeps whatever truth
    # it holds, including one a concurrent request warmed during this read),
    # and the rescue below turns it into the degraded empty.
    # What reaches the cache is only ever an answer that is allowed to live
    # out the duration: a real listing, an honest empty, or the [] of a
    # CONFIRMED stand-alone verdict — a gate memo that came from a RAISE
    # is not a verdict and caches nothing (see _clusters).
    def clusters
      client.clusters.load(
        cache.cache(:clusters) do
          listed = _clusters
          raise CLUSTERS_UNREAD if listed.nil?

          listed.map(&:attributes)
        end
      )
    rescue CLUSTERS_UNREAD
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

    delegate :servers, to: :client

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

    # The cluster an endpoint belongs to, or nil for a stand-alone host — and for a
    # fog too old to have read a cluster's node list, which is the same nothing as far
    # as a caller is concerned. PUBLIC by view contract: the VM form's volume
    # partial reads it on the resource to key the Shared-volume select, and a unit
    # suite that reaches private reads through send cannot see the NoMethodError the
    # page would hit at render — so every read the PLUGIN defines that the views and
    # helpers make on the resource belongs in this section. The pin in
    # test/models/hyperv_available_storage_domains_test.rb gates that set plus the
    # core-defined reads the views call, where a future plugin shadow below private
    # would fail exactly this way.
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

    # The cluster listing as a TRI-STATE: [] is a
    # VERDICT — a CONFIRMED stand-alone endpoint (two consistent asks, or
    # a fog without the vocabulary), or a cluster endpoint that honestly
    # lists nothing — and nil is "the read failed". The gate is no longer
    # a second live probe of its own that could disagree with the cache's
    # lifetime pick (and be flapped the same way): it IS the confirmed,
    # memoized cluster_endpoint? that built the cache object a few calls
    # up, so it costs no extra dial and one flap cannot write [] as a
    # verdict. A listing that raises through the retry is named once and
    # answers nil, which keeps it OUT of the cache — as does a gate memo
    # that came from a RAISE (the established fold keeps its words and its
    # false, but a could-not-answer is not a verdict and caches nothing).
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

    # The hosts a placement choice is made between: the endpoint on its own, or every
    # node of the cluster when it belongs to one. Get-VMHost answers for the machine it
    # ran on and nothing else, so a cluster's other nodes come from the cluster's node
    # list and their details from each node in turn — through that node's own client
    # (client_for_node, /5b), because fog's exact_host_connection capability
    # refuses to dial any name the resource's own client has not already spoken to,
    # and node.host would ride that client for every non-endpoint node (: the
    # VM tab's first load, refused on hv-node2). A node that cannot be reached stays
    # in the list with only its name: the machine form leans on this listing, and one
    # node being down is a thing to report, not a reason to hide the node or to fail
    # the page.
    def cluster_backed_hosts(cluster = nil)
      return client.hosts.all unless cluster

      cached_cluster_nodes(cluster).each_with_object([]) do |node, hosts|
        hosts << begin
          client_for_node(node.name).hosts.first
        rescue StandardError => e
          Rails.logger.warn "Hyper-V node #{node.name} is in cluster #{cluster.name} " \
                            "but not reachable over WinRM: #{e.message.lines.first}"
          node_only = client.hosts.new(name: node.name)
    # A node that answers the cluster but not WinRM is where the plugin learns a
    # node has gone quiet, so what it cached for that node while it answered goes
    # with it: a switch list read through an outage is a placement guess, and the
    # first read after the node comes back asks the node instead of serving that
    # list out its remaining lifetime. Nowhere else can this be noticed — a
    # cached switch list means the node is never asked, and a failed read means
    # there was nothing cached to drop.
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

    # A host still bound to this resource's shared endpoint client is the
    # node_only fallback cluster_backed_hosts builds for a node that answers
    # the cluster but not WinRM (two down nodes are a routine cluster
    # failure). Its read reaches the node through the ENDPOINT either way —
    # that is what node_only has always meant — but two of them may not ride
    # the one shared client at once (: the WinRM layer underneath a
    # fog client is per-connection scratch). Compose each one its own fresh
    # endpoint client, ON THIS THREAD, before it is queued: fog's
    # Collection#new binds the model to the client it came from, so handing
    # the name to fresh_endpoint_client moves the read to a private
    # connection with the same trust, opt-out and waits as the shared one,
    # and the same name keeps the same switches cache key.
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

    # How long this resource's listings are held. Core's own three hours suits a
    # stand-alone host: its node list and virtual switches change when an
    # administrator changes them, and each of those reads costs seconds of WinRM. A
    # cluster has no such quiet — nodes join, drain and stop answering without
    # touching the Foreman record, and Hyper-V gives out no event to listen for — so
    # its answers do not get to live as long. Five minutes puts a node that joined the
    # cluster into the next page load rather than hours away, and costs one re-read of
    # the cluster per page load.
    CLUSTER_CACHE_EXPIRY = 5.minutes

    # Core's cache object, built with the lifetime this endpoint deserves. The cluster
    # question is asked of fog rather than of the listings, because what is being
    # decided here is how long those listings live: reading them would ask the cache
    # object that is still being built.: the answer this builds on is the
    # gate's CONFIRMED one — one probe flap no longer gets to put a cluster
    # endpoint's listings under core's 3-hour default. When the probe itself
    # RAISED the answer is the established raise-fold — the false this file
    # refuses to call a verdict: that instance's cluster listing answers the
    # failed-read nil and caches nothing, and its other keys ride core's
    # default, as they do today.
    def cache
      @cache ||= if (ttl = hyperv_cache_ttl_seconds)
                   ComputeResourceCache.new(self, cache_duration: ttl.seconds)
                 elsif cluster_endpoint?
                   ComputeResourceCache.new(self, cache_duration: CLUSTER_CACHE_EXPIRY)
                 else
                   ComputeResourceCache.new(self)
                 end
    end

    # Which shape the cached listings hold: a stand-alone host's answers, or a named
    # cluster's. A cluster forming around an endpoint changes the cluster and not the
    # Foreman record, so nothing flushes the caches; naming the keys for the shape
    # means a resource that has started listing nodes cannot be served the stand-alone
    # answer it wrote when it was not. Parameterised because a deployment may be
    # running a cache store whose keys take no spaces.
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

    # W6: the per-cluster reads the pages and the placement path make over
    # and over — the node list, the shared-volume list, and the cluster's own
    # address answer — ride the same scoped, TTL'd cache as the hypervisor
    # listing. Each caches the fog attributes (or the raw JSON answer), never
    # the live models, so every reader rebuilds models on a fresh collection
    # and no stale model object is ever shared between requests.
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

    # The node list is the cached answer the cluster can prove wrong: a role is owned
    # by a node of this cluster by definition, so an owner the list does not name means
    # the cluster has a node Foreman has not been told about. The names are read from
    # the cache alone — checking against a fresh host read would answer the question
    # with the thing being checked. The hypervisor key is deliberately not touched: it
    # holds the endpoint node's own attributes, which a role moving to another node says
    # nothing about.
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
