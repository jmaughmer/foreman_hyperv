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

    # Edit Host disables the computer-name select, so reading node names from the
    # cluster avoids fanning out per-node WinRM host+switch probes on a cold edit.
    def edit_form_computers(cluster_name = nil)
      cluster = cluster_named(cluster_name)
      return hypervisors if cluster.nil?

      Array(cached_cluster_nodes(cluster))
    end

    # Internal control flow: tells the cache "this answer came from a FAILED
    # read — write nothing". Never crosses a public boundary.
    class ClustersUnread < StandardError; end

    # A failed read answers an empty list and caches nothing. The key holds the connection
    # fingerprint, so an edited connection reads live.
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

    # The cluster of the endpoint, or nil for a stand-alone host. Remembered per instance, so a
    # page does not ask once per row.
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

    def cached_node_addresses(&block)
      scoped_cache(node_addresses_cache_key, &block)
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

    # Clients are opened on this thread, because the request closes them; the reads run in
    # parallel. A cached host is rebuilt with the client of its node.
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

      reads = BoundedFanOut.map(work, limit: ClusterNodeServers::MAX_CONCURRENT_NODE_READS) do |item, _position|
        _index, node, node_client = item
        cold_node_host(node, node_client, cluster, fingerprint)
      end
      work.zip(reads) { |item, host| answers[item.first] = host }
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
      with_node_shell(node_client) do
        host = node_client.hosts.first
        attributes = host&.attributes
        if attributes && cache.cache_enabled?
          cache.write(node_hosts_cache_key(node.name, fingerprint), attributes)
          if endpoint_serves_node?(node.name) || (node_client.respond_to?(:hyperv_endpoint) &&
                                                  node_client.hyperv_endpoint.to_s.casecmp?(url.to_s))
            cache.write(hypervisor_cache_key, attributes)
          end
        end
        piggyback_switch_cache(host)
        host
      end
    rescue StandardError => e
      Rails.logger.warn "Hyper-V node #{node.name} is in cluster #{cluster.name} " \
                        "but not reachable over WinRM: #{e.message.lines.first}"
      nil
    end

    def with_node_shell(node_client, &block)
      return yield unless node_client.respond_to?(:with_reusable_shell, true)
      return yield unless node_client.respond_to?(:connection)

      node_client.send(:with_reusable_shell, node_client.connection('.'), &block)
    end

    # The client of the node is open, so its switches are read and cached as well. A failed read
    # costs nothing; the list reads them later.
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
      Array(cached_cluster_nodes(cluster)).count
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

    # The cache keys hold the kind of endpoint and the connection fingerprint. nil means the
    # kind is unknown: read live and cache nothing.
    def hyperv_cache_scope
      fingerprint = connection_fingerprint(hyperv_node_overrides)
      return @hyperv_cache_scope if defined?(@hyperv_cache_scope) && @hyperv_cache_scope_fingerprint == fingerprint

      @hyperv_cache_scope_fingerprint = fingerprint
      @hyperv_cache_scope = compute_hyperv_cache_scope(fingerprint)
    end

    # Remembered per connection fingerprint; a failed probe is remembered as nil.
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

    # An HMAC, so a cache key does not reveal the password. Every connection setting is part of
    # it, so an edit reads live. The key passphrase is hashed first.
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

    def cached_cluster_nodes(cluster)
      cached_rows(cluster, :cluster_nodes, :nodes) { cluster_nodes_cache_key(cluster) }
    end

    def cached_shared_volumes(cluster)
      cached_rows(cluster, :cluster_shared_volumes, :shared_volumes) { shared_volumes_cache_key(cluster) }
    end

    # Read once and cached as attributes: a cached answer makes no WinRM call. +request+ builds
    # the empty collection, +getter+ reads it, and the block answers the cache key. A cluster
    # without a service uses its own getter; anything but a collection is returned as it is.
    def cached_rows(cluster, request, getter)
      collection = cluster.service.public_send(request) if cluster.respond_to?(:service)
      unless collection.respond_to?(:load)
        collection = cluster.public_send(getter)
        return collection unless collection.respond_to?(:load) && collection.respond_to?(:all)

        return collection.load(scoped_cache(yield) { collection.all.map(&:attributes) })
      end

      collection.load(scoped_cache(yield) { cluster.public_send(getter).map(&:attributes) })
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
