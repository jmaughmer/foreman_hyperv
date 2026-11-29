# frozen_string_literal: true

module ForemanHyperv
  # Which virtual switches exist, and which node answers them.
  #
  # A virtual-switch read is per-node: the endpoint answers its own list with its
  # own GUIDs, and a switch present on three nodes is three different rows once a
  # machine is attached on one of them. So the fan-out asks every node of the
  # cluster and keeps NIL for a node whose read raised — silence is not the empty
  # list, and an empty list let a dropdown offer a switch that node would later
  # refuse — and the per-node membership is what both the create-time check and
  # the form's dimming read.
  #
  # Included into ForemanHyperv::Hyperv: the listings are the surface the forms
  # and the switch_hosts route call; the fan-out stays private.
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

    # Core renders this from one flat list of network objects. With a cluster named
    # the choices are the switches its nodes have, which is not one host's list: a
    # virtual switch exists per node, and the same name on two nodes is two switches
    # with two GUIDs. A machine is connected by name, so names are what this lists —
    # all of them, including a name one node is missing, because dropping it silently
    # would leave the user wondering where the switch they built went. What is missing
    # where is logged, and what a node ANSWERS it is missing (as opposed to what its
    # read left unknown —, see read_node_switches) now also gates the create
    # before any machine exists (validate_nic_switches_on_node!) and dims the option
    # in the form (hypervHostChange). The nodes are asked CONCURRENTLY; what
    # each read costs and why the answer does not depend on which node answers first
    # is recorded on read_node_switches.
    def available_networks(cluster_id = nil)
      cluster = cluster_named(cluster_id)
      return api_networks(switches(nil)) if cluster.nil?

      hosts = cluster_backed_hosts(cluster)
      return api_networks(switches(nil)) if hosts.empty?

      switches_by_host = read_node_switches(hosts)
      first_by_name = {}
      switches_by_host.each_value { |list| Array(list).each { |sw| first_by_name[sw.name] ||= sw } }
    # Only a COMPLETED read can prove absence. A node that did not
    # answer holds nil and is excluded from the shared set and from the
    # missing-where warnings below — folding silence into an empty list let
    # one down node shrink the shared set and log every switch as missing
    # there, which is how an outage used to rewrite the cluster's facts.
      answered = switches_by_host.compact
      shared = answered.values.map { |list| list.map(&:name) }.reduce(:&) || []
      (first_by_name.keys - shared).each do |name|
        without = answered.reject { |_host, list| list.any? { |sw| sw.name == name } }.keys
        Rails.logger.warn "Hyper-V switch #{name} is missing from #{without.join(', ')} in cluster #{cluster.name}"
      end

      first_by_name.values.map { |sw| ApiNetwork.new(sw.name, sw.id, nil, sw.name, nil) }
    end

    # Which switch NAMES each node of the placement answers, as
    # {host name => [names] | nil}. This is the per-node membership
    # available_networks already computes and discards, kept: the VM form's
    # Computer Name select filters its switch dropdown with it (the web edit
    # form offers no owner change — its host select is disabled and submits no
    # computer — but the map is not create-only: see the gate's note on
    # updates), and the gate reuses it from the same per-node cache entries
    # switches(host) maintains. nil is
    # UNKNOWN, never empty-by-assumption: a node whose read raised says
    # "could not be confirmed", and every consumer must fail open on it.
    # A stand-alone resource (or a cluster read that gave no nodes) answers
    # with the endpoint alone — the same fallback available_networks takes.
    def switch_hosts_map(cluster_id = nil)
      cluster = cluster_named(cluster_id)
      hosts = cluster ? cluster_backed_hosts(cluster) : []
      return endpoint_switch_hosts if hosts.empty?

      read_node_switches(hosts).transform_values { |list| list&.map(&:name) }
    end

    # The endpoint's own switch list as plain {id, name} pairs — the
    # exact pairs the NIC partial's dropdown is built from (hyperv_networks →
    # switches(nil)), which lets a consumer turn a dropdown GUID back into
    # the name the nodes actually speak (: names survive to fog, GUIDs
    # do not). nil on a read that did not answer, same three states as
    # switch_hosts_map.
    def endpoint_switch_list
      switches(nil).map { |sw| { id: sw.id, name: sw.name } }
    rescue StandardError => e
      Rails.logger.warn "Hyper-V switches for the endpoint could not be read: #{e.message.lines.first}"
      nil
    end

    # The stand-alone arm of switch_hosts_map. The endpoint's name is
    # whatever the endpoint's hypervisor listing reports — the same name the
    # form's Computer Name select would hold (form_computers answers
    # #hypervisors here).
    # The value is the list of NAMES, matching the clustered arm's shape: the
    # pairs live only in endpoint_switch_list, for consumers that must turn a
    # dropdown GUID back into a name. Public like its siblings; it is an
    # internal arm, not a consumer API.
    def endpoint_switch_hosts
      { hypervisors.first&.name => endpoint_switch_list&.pluck(:name) }
    end


    private

    # The nodes' switch reads fan out CONCURRENTLY, on the same bounded
    # pool the instance listing runs and for the same measured reason.
    # One cold node switch read is ~4-5 RTT, so the sequential loop serialized
    # a four-node cluster's cold host-form and /available_networks calls into
    # ~15-20 s of pure wire time at the satellite budget this fork documents
    # (whole-fork review 2026-11-26) — the last sequential remote fan-out on a
    # user-facing path.
    #
    # Nothing is shared across the threads. cluster_backed_hosts has already
    # resolved every host ON THIS THREAD onto a fog client no other worker
    # holds: reachable nodes onto their own node's client (client_for_node),
    # and the unreachable ones — the node_only fallbacks — onto a FRESH
    # endpoint client handed over here before they are queued, because their
    # fallback client is the resource's shared one and 's doctrine
    # forbids two threads on one client (the WinRM layer is per-connection
    # scratch: hyperv.rb's fresh_endpoint_client comment); the swap is
    # answer-preserving — the read still runs through the endpoint, which is
    # what node_only has always meant. The resource's own lazy memos this
    # path reads — the fog client and the cache object — were composed on
    # this thread by the cluster lookup that precedes this method; and core's
    # ComputeResourceCache rides Rails.cache, whose stores are mutexed, one
    # distinct key per node.
    # The pool cap is the listing's constant rather than a copy of it because
    # the bound the two fan-outs share is the WinRM per-user shell budget.
    #
    # What the fan-out must not change is the answer. Each read is exactly the
    # switches(host) call the sequential loop made — same per-node cache entry,
    # same fail-soft (a node that cannot answer costs its switches and nothing
    # else, logged with the same line) — and every answer lands at its SOURCE
    # POSITION however the threads interleave, so the union's first-wins order
    # stays the order the cluster names its nodes. changed one thing:
    # an unanswered node holds NIL, not the empty list, so downstream readers
    # say "could not be confirmed" for it instead of counting its switches as
    # known-absent (see the rescue below for the harm the old fold caused).
    def read_node_switches(hosts)
      answers = Array.new(hosts.size)
      queue = Queue.new
      hosts.each_with_index { |host, index| queue << [index, own_client_host(host)] }
      workers = [hosts.size, ClusterNodeServers::MAX_CONCURRENT_NODE_READS].min.times.map do
        Thread.new do
          until (item = pop_drain(queue)).nil?
            index, host = item
            answers[index] =
              begin
                switches(host)
              rescue StandardError => e
                Rails.logger.warn "Hyper-V switches for #{host.name} could not be read: #{e.message.lines.first}"
    # Silence is NOT "no switches". A node whose read
    # raised answers nil, and every consumer downstream must say
    # "could not be confirmed" for it — folding silence into the
    # empty list let one down node pose as a node holding no
    # switches, which shrank available_networks' shared set and
    # logged every switch as missing there.
                nil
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
