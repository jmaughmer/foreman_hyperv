# frozen_string_literal: true

module ForemanHyperv
  # Maps virtual switches to their responding node. Fan-out reads every cluster
  # node concurrently; a node that raised answers nil (unknown), never empty.
  module SwitchListing
    def switches(host)
      host ||= default_switch_host
      # The cluster-listing flap answers an empty hypervisor list: there is no
      # node to dial, and the honest answer is no switches — logged, never
      # cached, and retried on the next call.
      if host.nil?
        Rails.logger.warn 'Hyper-V switches could not be read: the endpoint lists no nodes'
        return []
      end

      client.switches.load(
        cache.cache(switches_cache_key(host)) do
          host.switches.all.map(&:attributes)
        end
      )
    end

    ApiNetwork = Struct.new(:name, :id, :datacenter, :virtualswitch, :vlanid)

    # All switch names across cluster nodes; only a completed read proves absence.
    def direct_available_networks(cluster_id = nil)
      cluster = cluster_named(cluster_id)
      return api_networks(switches(nil)) if cluster.nil?

      hosts = cluster_backed_hosts(cluster)
      return api_networks(switches(nil)) if hosts.empty?

      switches_by_host = read_node_switches(hosts)
      first_by_name = {}
      switches_by_host.each_value { |list| Array(list).each { |sw| first_by_name[sw.name] ||= sw } }
      # Only a completed read proves absence; unanswered nodes (nil) are excluded
      # from the shared set so silence cannot masquerade as an empty switch list.
      answered = switches_by_host.compact
      shared = answered.values.map { |list| list.map(&:name) }.reduce(:&) || []
      (first_by_name.keys - shared).each do |name|
        without = answered.reject { |_host, list| list.any? { |sw| sw.name == name } }.keys
        Rails.logger.warn "Hyper-V switch #{name} is missing from #{without.join(', ')} in cluster #{cluster.name}"
      end

      first_by_name.values.map { |sw| ApiNetwork.new(sw.name, sw.id, nil, sw.name, nil) }
    end

    # Per-node switch name map: {host name => [names] | nil}. nil is UNKNOWN.
    def switch_hosts_map(cluster_id = nil)
      cluster = cluster_named(cluster_id)
      hosts = cluster ? cluster_backed_hosts(cluster) : []
      return endpoint_switch_hosts if hosts.empty?

      read_node_switches(hosts).transform_values { |list| list&.map(&:name) }
    end

    # The endpoint's own switches as [{id, name}]; nil if unreadable.
    # Memoised per instance (one request): the double call a standalone
    # switch_hosts request makes resolves to one read. A failed read is not
    # memoised — the next ask retries.
    def endpoint_switch_list
      return @endpoint_switch_list if defined?(@endpoint_switch_list)

      @endpoint_switch_list = switches(nil).map { |sw| { id: sw.id, name: sw.name } }.freeze
    rescue StandardError => e
      Rails.logger.warn "Hyper-V switches for the endpoint could not be read: #{e.message.lines.first}"
      nil
    end

    # Stand-alone arm: endpoint switches under the first hypervisor's name.
    def endpoint_switch_hosts
      { hypervisors.first&.name => endpoint_switch_list&.pluck(:name) }
    end

    private

    # On a cluster with a cold hypervisor cache, reuse the endpoint host so
    # switches(nil) does not fan out WinRM host+switch reads across every node.
    def default_switch_host
      return hypervisors.first unless cluster_endpoint?
      return nil if endpoint_cluster.nil?
      return hypervisors.first if cache.cache_enabled? && cache.read(hypervisors_cache_key)

      host = hypervisor
      host.name.present? ? host : nil
    end

    # The switches of each host by host name; nil for a host that did not answer. A cached host
    # costs no worker and no new client.
    def read_node_switches(hosts)
      cached = lambda do |host|
        rows = cache.read(switches_cache_key(host)) if cache.cache_enabled?
        client.switches.load(rows) if rows
      end
      answers = NodeFanOut.cache_first(hosts, cached: cached) { |host| cold_node_switches(host) }
      hosts.map(&:name).zip(answers).to_h
    end

    # The cold read on the worker's own client: the fresh client is composed
    # inside the begin, so the ensure's close contains its whole lifetime — a
    # worker that dies mid-item leaks no client. A client that refuses the
    # close is noise, not a read failure: the read already answered.
    def cold_node_switches(host)
      worker_host = own_client_host(host)
      begin
        switches(worker_host)
      rescue StandardError => e
        Rails.logger.warn "Hyper-V switches for #{host.name} could not be read: " \
                          "#{e.message.lines.first}"
        nil
      ensure
        unless worker_host.equal?(host)
          begin
            worker_host.service.close
          rescue StandardError
            nil
          end
        end
      end
    end

    def api_networks(list)
      list.map { |switch| ApiNetwork.new(switch.name, switch.id, nil, switch.name, nil) }
    end
  end
end
