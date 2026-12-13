# frozen_string_literal: true

require 'openssl'

module ForemanHyperv
  # What the endpoint says exists: clusters, nodes, shared volumes, the
  # hypervisor's own limits, and the cache that keeps a WAN page from re-asking.
  # Cache keys carry the resource's own scope; a read that flaps retries once and
  # then says nothing — where nothing is never rendered as empty.
  module ClusterInventory
    include ForemanHyperv::FlapRetry

    # Nodes join, drain and stop answering without touching the Foreman record.
    CLUSTER_CACHE_EXPIRY = 5.minutes

    def available_hypervisors
      client.hosts.load(
        scoped_cache(hypervisors_cache_key) do
          cluster = endpoint_cluster
          raise ClustersUnread if cluster.nil? && cluster_endpoint?

          cluster_backed_hosts(cluster).map(&:attributes)
        end
      )
    rescue ClustersUnread
      client.hosts.load([])
    end
    # NOT #hosts: core owns that name for the Foreman machines on this resource.
    alias hypervisors available_hypervisors

    def form_computers(cluster_name = nil)
      cluster = cluster_named(cluster_name)
      return hypervisors if cluster.nil?

      cluster_backed_hosts(cluster)
    end

    # Internal control flow: tells the cache "this answer came from a FAILED
    # read — write nothing". Never crosses a public boundary.
    class ClustersUnread < StandardError; end

    # A failed read answers an empty listing but caches NOTHING; only an answer
    # allowed to live out the duration reaches the cache. The key rides the
    # connection fingerprint: any connection edit reads live, as the doctrine
    # on connection_fingerprint states (the shape scope cannot serve this key —
    # hyperv_cache_scope would recurse through clusters).
    def clusters
      client.clusters.load(
        cache.cache(clusters_cache_key) do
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
      cache.cache(hypervisor_cache_key) { live_hypervisor_attributes }
    end

    # The dial itself: an explicit Test Connection takes this path, so a
    # click is never answered from a warm cache.
    def live_hypervisor_attributes
      client.hosts.first&.attributes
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

    # The cluster an endpoint belongs to, or nil for a stand-alone host.
    # Memoised per resource instance: the index page asks once per clustered
    # row, and a listing that cannot be read must not make every row re-dial
    # the flap pair. fog's own memoized probe answers the gate, not a fresh
    # dial.
    def endpoint_cluster
      return @endpoint_cluster if instance_variable_defined?(:@endpoint_cluster)

      @endpoint_cluster =
        begin
          cluster_endpoint? ? clusters.first : nil
        rescue StandardError
          nil
        end
    end

    # A list that cannot be read answers nil: no guess, no dead page. The
    # endpoint's own cluster's cached node list answers first — the Edit Host
    # form renders right after the inventory read populated it, and a
    # preferred-owners save must not re-dial what the request already holds.
    def cluster_node_names
      cluster = endpoint_cluster
      nodes = cluster ? cached_cluster_nodes(cluster) : client.cluster_nodes
      names = Array(nodes).map { |node| node.name.to_s.strip }.reject(&:empty?).sort
      names.presence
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
      read_through_flap(FLAP_READ_ATTEMPTS) { client.clusters.all }
    end

    def cluster_named(identifier)
      return nil if identifier.blank?

      clusters.detect { |cluster| cluster.id == identifier || cluster.name == identifier }
    end

    # Each node through its own node client; an unreachable node stays in the
    # list with only its name. Memoized per instance: one request walks the
    # node ladder once, however many listings ask for it.
    def cluster_backed_hosts(cluster = nil)
      return client.hosts.all unless cluster

      @cluster_backed_hosts ||= {}
      key = cluster.name.to_s
      @cluster_backed_hosts[key] ||= build_cluster_backed_hosts(cluster)
    end

    def build_cluster_backed_hosts(cluster)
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

    # Clients are dialed on the caller thread — the request's registry owns
    # them; cold reads fan out, warm rows answer without a thread. A cold read
    # hands over the node client's own host object (fog binds it to that
    # client, routing later reads through the node); cached attributes rebuild
    # through the same per-node client, one positional hash (what fog's
    # hosts.new accepts).
    def read_node_hosts(nodes, cluster)
      fingerprint = connection_fingerprint(hyperv_node_overrides)
      answers = Array.new(nodes.size)
      work = []
      nodes.each_with_index do |node, index|
        node_client = dial_node_client(node, cluster)
        next if node_client.nil?

        cached = cache.cache_enabled? ? cache.read(node_hosts_cache_key(node.name, fingerprint)) : nil
        if cached
          answers[index] = node_client.hosts.new(cached)
        else
          work << [index, node, node_client]
        end
      end
      return answers if work.empty?

      queue = Queue.new
      work.each { |item| queue << item }
      workers = [work.size, ClusterNodeServers::MAX_CONCURRENT_NODE_READS].min.times.map do
        Thread.new do
          Rails.application.executor.wrap do
            until (item = ForemanHyperv::QueueDrain.pop(queue)).nil?
              index, node, node_client = item
              answers[index] = cold_node_host(node, node_client, cluster, fingerprint)
            end
          end
        end
      end
      workers.each(&:join)
      answers
    end

    def dial_node_client(node, cluster)
      client_for_node(node.name)
    rescue StandardError => e
      Rails.logger.warn "Hyper-V node #{node.name} is in cluster #{cluster.name} but could not be addressed: " \
                        "#{e.class}: #{e.message.lines.first.to_s.strip}"
      nil
    end

    def cold_node_host(node, node_client, cluster, fingerprint)
      host = node_client.hosts.first
      attributes = host&.attributes
      cache.write(node_hosts_cache_key(node.name, fingerprint), attributes) if attributes && cache.cache_enabled?
      piggyback_switch_cache(host)
      host
    rescue StandardError => e
      Rails.logger.warn "Hyper-V node #{node.name} is in cluster #{cluster.name} " \
                        "but not reachable over WinRM: #{e.message.lines.first}"
      nil
    end

    # The switch piggyback: the cold pass already rides the node's own client,
    # so filling the switch cache here costs the later switch listing its
    # whole node walk — a warm render makes zero extra switch calls. An
    # already-warm entry stays, and a failed switch read costs nothing: the
    # listing re-reads it cold.
    def piggyback_switch_cache(host)
      return unless host && cache.cache_enabled?

      key = switches_cache_key(host)
      return unless cache.read(key).nil?

      cache.write(key, host.switches.all.map(&:attributes))
    rescue StandardError
      nil
    end

    def node_hosts_cache_key(node_name, fingerprint)
      :"node-hosts-#{node_name.to_s.parameterize.presence || node_name}-#{fingerprint}"
    end

    # Two threads may not queue on the one shared client, so compose a fresh one.
    def own_client_host(host)
      return host unless host.service.equal?(client)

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
                   ForemanHyperv::ShortLivedCache.new(self, entry_duration: ttl.seconds)
                 elsif cluster_endpoint?
                   ForemanHyperv::ShortLivedCache.new(self, entry_duration: CLUSTER_CACHE_EXPIRY)
                 else
                   ComputeResourceCache.new(self)
                 end
    end

    # The listings' shape rides in the keys, so a node-listing resource is never
    # served its old stand-alone answer, and the connection fingerprint rides
    # too: any connection edit — credentials, transport posture, node overrides —
    # reads live. nil = indeterminate: read live, cache nothing — a probe that
    # raised or a cluster listing that failed to answer must not pin the
    # listings under either shape.
    def hyperv_cache_scope
      fingerprint = connection_fingerprint(hyperv_node_overrides)
      return @hyperv_cache_scope if defined?(@hyperv_cache_scope) && @hyperv_cache_scope_fingerprint == fingerprint

      @hyperv_cache_scope_fingerprint = fingerprint
      @hyperv_cache_scope = compute_hyperv_cache_scope(fingerprint)
    end

    # The scope's own walk, memoized per connection: a probe that raised pins
    # nil for the instance (a flapped verdict reads live and caches nothing),
    # and any connection edit — the fingerprint changing — re-scopes, so no
    # pre-edit answer survives an edit. The fingerprint itself is a cheap
    # local digest; what the memo spares is the cluster walk.
    def compute_hyperv_cache_scope(fingerprint)
      verdict = cluster_endpoint?
      return nil if @cluster_probe_raised

      shape =
        if verdict
          cluster = clusters.first
          cluster && (cluster.name.to_s.parameterize.presence || 'cluster')
        else
          'standalone'
        end
      shape && "#{shape}-#{fingerprint}"
    end

    def hypervisors_cache_key
      scope = hyperv_cache_scope
      scope && :"#{scope}-hypervisors"
    end

    # Secret-free and rotation-aware: an HMAC under the application's key
    # generator, so a cache-key listing is not a password oracle, and any
    # connection edit — credentials, transport posture, the timeout window
    # a read may succeed inside, or the SCVMM management mode/server/port —
    # reads live. The three SCVMM keys ride every fingerprint so a mode
    # switch or server/port edit invalidates the cached answers, fabric
    # included. The key passphrase rides pre-hashed: the raw secret never
    # joins the material string.
    def connection_fingerprint(*extra)
      material = [url, user, password, hyperv_ssl_verify, hyperv_ca_trust_path, hyperv_transport,
                  hyperv_realm, hyperv_service, hyperv_client_cert, hyperv_client_key,
                  OpenSSL::Digest::SHA256.hexdigest(hyperv_key_pass.to_s),
                  hyperv_operation_timeout, hyperv_receive_timeout,
                  hyperv_management_mode, hyperv_scvmm_server, hyperv_scvmm_port, *extra].join("\u0000")
      key = Rails.application.key_generator.generate_key('foreman_hyperv/cache-fingerprint', 32)
      OpenSSL::HMAC.hexdigest('SHA256', key, material)[0, 16]
    end

    def hypervisor_cache_key
      :"hypervisor-#{connection_fingerprint}"
    end

    def switches_cache_key(host)
      name = host.name.to_s.parameterize.presence || host.name
      :"#{name}-switches-#{connection_fingerprint(hyperv_node_overrides)}"
    end

    def clusters_cache_key
      :"clusters-#{connection_fingerprint}"
    end

    def cluster_nodes_cache_key(cluster)
      scope = hyperv_cache_scope
      scope && :"#{scope}-cluster-nodes-#{cluster.name.to_s.parameterize.presence || 'cluster'}"
    end

    def shared_volumes_cache_key(cluster)
      scope = hyperv_cache_scope
      scope && :"#{scope}-shared-volumes-#{cluster.name.to_s.parameterize.presence || 'cluster'}"
    end

    def node_addresses_cache_key
      scope = hyperv_cache_scope
      scope && :"#{scope}-node-addresses"
    end

    # A nil key is an indeterminate scope: the read runs live and nothing is written.
    def scoped_cache(key, &block)
      return yield if key.nil?

      cache.cache(key, &block)
    end

    # The read runs once per TTL and later calls load cached attributes onto a
    # fresh collection. The cluster's own nodes/shared_volumes getters dial
    # eagerly, so the cache wraps the getter and hydration rides the
    # service's collection — a warm hit makes ZERO WinRM calls, a cold miss
    # exactly one. A cluster that names no builder service (a stand-in, a
    # proxy) rides the getter's own ladder instead; an answer that is not a
    # collection passes through untouched: no load, no caching.
    def cached_cluster_nodes(cluster)
      collection = cluster.service.cluster_nodes if cluster.respond_to?(:service)
      return cluster_nodes_ladder(cluster) unless collection.respond_to?(:load)

      collection.load(
        scoped_cache(cluster_nodes_cache_key(cluster)) do
          cluster.nodes.map(&:attributes)
        end
      )
    end

    def cached_shared_volumes(cluster)
      collection = cluster.service.cluster_shared_volumes if cluster.respond_to?(:service)
      return cluster_shared_volumes_ladder(cluster) unless collection.respond_to?(:load)

      collection.load(
        scoped_cache(shared_volumes_cache_key(cluster)) do
          cluster.shared_volumes.map(&:attributes)
        end
      )
    end

    # The pre-seam ladder: the getter's own collection hydrates and dials —
    # what every stand-in and proxy rides, and what passes through untouched
    # when the answer is not a collection.
    def cluster_nodes_ladder(cluster)
      nodes = cluster.nodes
      return nodes unless nodes.respond_to?(:load) && nodes.respond_to?(:all)

      nodes.load(scoped_cache(cluster_nodes_cache_key(cluster)) { nodes.all.map(&:attributes) })
    end

    def cluster_shared_volumes_ladder(cluster)
      volumes = cluster.shared_volumes
      return volumes unless volumes.respond_to?(:load) && volumes.respond_to?(:all)

      volumes.load(scoped_cache(shared_volumes_cache_key(cluster)) { volumes.all.map(&:attributes) })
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
      return if key.nil?

      cached = cache.read(key)
      return if cached.blank?

      names = Array(cached).map { |attrs| attrs[:name] || attrs['name'] }.compact.map(&:downcase)
      invalidate_hyperv_cache(key) unless names.include?(node_name.to_s.downcase)
    rescue StandardError => e
      Rails.logger.warn "The cached Hyper-V node list for #{name} could not be inspected: #{e.message.lines.first}"
    end
  end
end
