# frozen_string_literal: true

module ForemanHyperv
  # Which virtual switches exist, and which node answers them. A switch read
  # is per-node: the endpoint answers its own list with its own GUIDs, and a
  # switch present on three nodes is three different rows once a machine is
  # attached on one of them. The fan-out asks every node of the cluster and
  # keeps NIL for a node whose read raised — silence is not the empty list —
  # and the per-node membership is what both the create-time check and the
  # form's dimming read. Included into ForemanHyperv::Hyperv.
  module SwitchListing
    def switches(host)
      host ||= hypervisors.first
      client.switches.load(
        cache.cache(switches_cache_key(host)) do
          host.switches.all.map(&:attributes)
        end
      )
    end

    # Core's api/v2/compute_resources/available_networks.rabl renders a flat
    # collection of VMware/libvirt flavoured network objects. Hyper-V exposes
    # virtual switches instead of fog networks, and the switch models are
    # bound to a live connection, so map them into plain structs.
    ApiNetwork = Struct.new(:name, :id, :datacenter, :virtualswitch, :vlanid)

    # Core renders this from one flat list of network objects. With a cluster
    # named the choices are the switches its nodes have — the same name on two
    # nodes is two switches with two GUIDs — and a machine is connected by
    # name, so names are what this lists, all of them: dropping one a node is
    # missing would leave the user wondering where the switch they built went.
    # What a node ANSWERS it is missing gates the create and dims the option;
    # what its read left unknown does neither.
    def available_networks(cluster_id = nil)
      cluster = cluster_named(cluster_id)
      return api_networks(switches(nil)) if cluster.nil?

      hosts = cluster_backed_hosts(cluster)
      return api_networks(switches(nil)) if hosts.empty?

      switches_by_host = read_node_switches(hosts)
      first_by_name = {}
      switches_by_host.each_value { |list| Array(list).each { |sw| first_by_name[sw.name] ||= sw } }
      # Only a COMPLETED read can prove absence. A node that did not answer
      # holds nil and is excluded from the shared set and the missing-where
      # warnings — folding silence into an empty list let one down node rewrite
      # the cluster's facts during an outage.
      answered = switches_by_host.compact
      shared = answered.values.map { |list| list.map(&:name) }.reduce(:&) || []
      (first_by_name.keys - shared).each do |name|
        without = answered.reject { |_host, list| list.any? { |sw| sw.name == name } }.keys
        Rails.logger.warn "Hyper-V switch #{name} is missing from #{without.join(', ')} in cluster #{cluster.name}"
      end

      first_by_name.values.map { |sw| ApiNetwork.new(sw.name, sw.id, nil, sw.name, nil) }
    end

    # Which switch NAMES each node of the placement answers, as
    # {host name => [names] | nil} — the per-node membership available_networks
    # computes and discards, kept: the VM form's Computer Name select filters
    # its switch dropdown with it, and the gate reuses it from the same
    # per-node cache entries. nil is UNKNOWN, never empty-by-assumption, and
    # every consumer must fail open on it.
    def switch_hosts_map(cluster_id = nil)
      cluster = cluster_named(cluster_id)
      hosts = cluster ? cluster_backed_hosts(cluster) : []
      return endpoint_switch_hosts if hosts.empty?

      read_node_switches(hosts).transform_values { |list| list&.map(&:name) }
    end

    # The endpoint's own switch list as plain {id, name} pairs — the exact
    # pairs the NIC partial's dropdown is built from, which lets a consumer
    # turn a dropdown GUID back into the name the nodes speak (names survive
    # to fog, GUIDs do not). nil on a read that did not answer.
    def endpoint_switch_list
      switches(nil).map { |sw| { id: sw.id, name: sw.name } }
    rescue StandardError => e
      Rails.logger.warn "Hyper-V switches for the endpoint could not be read: #{e.message.lines.first}"
      nil
    end

    # The stand-alone arm of switch_hosts_map: the endpoint's own switch list
    # under the name the form's Computer Name select holds.
    def endpoint_switch_hosts
      { hypervisors.first&.name => endpoint_switch_list&.pluck(:name) }
    end

    private

    # The nodes' switch reads fan out CONCURRENTLY, on the same bounded pool
    # the instance listing runs on — one cold node switch read is ~4-5 RTT, and
    # the sequential loop serialized a four-node cold host form into ~15-20 s
    # of pure wire time.
    #
    # Nothing is shared across the threads: every host was resolved on THIS
    # thread onto a client no other worker holds — reachable nodes onto their
    # own node's client, unreachable node_only fallbacks onto a FRESH endpoint
    # client handed over before queueing (and closed after the worker is done —
    # R3). The pool cap is the listing's constant: the shared bound is the
    # WinRM per-user shell budget.
    #
    # The answer does not change — same reads, same cache entries, same
    # fail-soft, landing at their SOURCE POSITION. One thing did: an unanswered
    # node holds NIL, not the empty list.
    def read_node_switches(hosts)
      answers = Array.new(hosts.size)
      queue = Queue.new
      hosts.each_with_index do |host, index|
        swapped = host.respond_to?(:service) && host.service.equal?(client)
        queue << [index, swapped ? own_client_host(host) : host, swapped]
      end
      workers = [hosts.size, ClusterNodeServers::MAX_CONCURRENT_NODE_READS].min.times.map do
        Thread.new do
          Rails.application.executor.wrap do
            until (item = pop_drain(queue)).nil?
              index, worker_host, swapped = item
              answers[index] =
                begin
                  switches(worker_host)
                rescue StandardError => e
                  Rails.logger.warn "Hyper-V switches for #{worker_host.name} could not be read: #{e.message.lines.first}"
                  # Silence is NOT "no switches": a raised read answers nil and consumers
                  # must say "could not be confirmed" — the empty fold let one down node
                  # pose as a node holding no switches.
                  nil
                ensure
                  if swapped && worker_host.respond_to?(:service) && worker_host.service.respond_to?(:close)
                    begin
                      worker_host.service.close
                    rescue StandardError
                      nil
                    end
                  end
                end
            end
          end
        end
      end
      workers.each(&:join)
      hosts.each_with_index.to_h { |host, index| [host.name, answers[index]] }
    end

    def api_networks(list)
      list.map { |switch| ApiNetwork.new(switch.name, switch.id, nil, switch.name, nil) }
    end
  end
end
