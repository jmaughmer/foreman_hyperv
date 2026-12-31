# frozen_string_literal: true

require 'test_helper'

# on a cluster, the instance list must list the cluster's machines,
# not just the ones the endpoint node happens to have registered.
#
# The shape this solves: Get-VM answers for the
# machines registered on the node it ran on and NOTHING else. A clustered
# machine owned by another node is invisible to the endpoint's read — a
# machine owned by NODE2 never appeared on the list page at all, which is
# also why its UI Delete could not be aimed at it from there. Actions solve
# this per machine: find_vm_by_uuid asks the
# cluster who owns the machine and reads that node . The list
# never got the same treatment, so the page could only ever show a subset, and
# "the machine is gone" was indistinguishable from "another node owns it".
#
# What this suite pins, in the order the claims get stronger:
#
#   1. every node's registrations join the list, joined by machine id
#      case-insensitively (the cluster reports GUIDs upper-case, the plugin
#      holds them lower-case) with the endpoint's own rows kept — this is
#      ADDITIVE: a machine the endpoint can answer for is never displaced by
#      a node's answer;
#   2. a node that will not answer does not blank the page (nodes drain, join
#      and stop answering with no event Foreman is told about), but the
#      endpoint's own refusal still surfaces: a page whose one guaranteed
#      read failed is not a listing, it is an error;
#   3. stand-alone endpoints keep the exact legacy behaviour — the live
#      fog collection, one read, no node vocabulary asked;
#   4. reads are per call: the fog collection this replaces is live, and a
#      list that cached across calls would resurrect the delete-a-row-see-a-
#      ghost failure this page has already had once.
#   5. the list answers the shape core walks: .each (the Associate VMs action
#      iterates vms directly), and the core loading hint never reaches a read;
#   6. the association match never queries with a nil MAC — an unassigned
#      (all-zero) adapter binds an unrelated host — and reads every adapter
#      on a node in ONE batched shell, falling back to the per-machine read
#      when the batch fails.
class HypervCrossNodeListingTest < ActiveSupport::TestCase
  HOST = 'node1'
  CR_URL = "http://#{HOST}:5985/wsman".freeze
  VM_WEB01 = '3323c48a-a1bb-4609-b25d-b02013bc701f'
  NODE2_VM = '77771111-2222-3333-4444-555566667777'
  PLAIN = 'cccc1111-2222-3333-4444-555566667777'

  # A listed machine: the identity the union keys on, plus a name. The
  # association rows also carry the node that owns the machine (the memo's
  # key), the fog its batch read rides, and the live adapters the fallback
  # read answers.
  VmDouble = Struct.new(:id, :name, :computer_name, :service, :network_adapters, keyword_init: true) do
    # The wire shape: the rows hop serializes inside itself, and the consumer
    # rehydrates from plain attributes — the members the registration column
    # and the adapter fallback read, carried through the round trip.
    def attributes
      { id: id, name: name, computer_name: computer_name,
        service: service, network_adapters: network_adapters }
    end
  end

  # An adapter of the per-machine fallback read: the reader answers nil for
  # an unassigned MAC, exactly like the batch normalization does.
  NicDouble = Struct.new(:mac)

  # The colon form the association answers; the wire carries bare hex.
  ASSOC_MAC = '00:15:5d:1a:2b:3c'

  # The role the cluster's index carries, to the shape vm_registration reads.
  RoleDoubleLike = Struct.new(:owner_node, :auto_failback)

  # A fog Servers collection, counting every read so liveness and the
  # one-read-per-node claims are observable, recording the filters each read
  # rode, and answering .each like the fog collection it replaces (core
  # walks the instance list with it).
  class ServersDouble
    include Enumerable

    attr_reader :calls, :filters_seen

    def initialize(machines, raise_error: nil)
      @machines = machines
      @raise_error = raise_error
      @calls = 0
      @filters_seen = []
    end

    def all(filters = {})
      # fog's Collection#all splats the filters (**filters): nil is a
      # TypeError there, and the union must not introduce a call shape the
      # collection it replaces rejected.
      raise TypeError, 'no implicit conversion of nil into Hash' if filters.nil?

      @filters_seen << filters
      @calls += 1
      raise @raise_error if @raise_error

      @machines
    end

    def each(&block)
      all.each(&block)
    end

    # The consumer's rehydrate: the hop's plain attributes become the
    # listing's rows, bound to the request's own client — no remote read.
    def load(rows)
      Array(rows).map do |row|
        VmDouble.new(id: row[:id], name: row[:name], computer_name: row[:computer_name],
                     service: row[:service], network_adapters: row[:network_adapters])
      end
    end

    def get(identifier = nil, **_filters)
      all.find { |vm| vm.id.to_s.casecmp?(identifier.to_s) }
    end
  end

  NodeDouble = Struct.new(:name)

  # The endpoint's fog client on a clustered build: its own servers, the
  # cluster's node list, and the scripted answer to the association's batch
  # adapter read (one answer per node, recorded per call).
  class ClusterFogDouble
    attr_reader :servers_collection, :nodes, :adapter_reads

    def initialize(servers, node_names, adapters: nil, adapter_error: nil)
      @servers_collection = servers
      @nodes = node_names.map { |n| NodeDouble.new(n) }
      @adapters = adapters
      @adapter_error = adapter_error
      @adapter_reads = []
    end

    def servers(_attrs = {})
      @servers_collection
    end

    def cluster_nodes
      Struct.new(:nodes) { def all = nodes }.new(@nodes)
    end

    def supports_clusters?
      true
    end

    def get_vm_network_adapter(**options)
      @adapter_reads << options
      raise @adapter_error if @adapter_error

      @adapters
    end
  end

  # A stand-alone endpoint: the cluster vocabulary is answered, but the
  # endpoint is not a cluster.
  class StandaloneFogDouble < ClusterFogDouble
    def supports_clusters?
      false
    end
  end

  def endpoint_machines
    [
      VmDouble.new(id: VM_WEB01, name: 'web-vm01.example.com'),
      VmDouble.new(id: PLAIN, name: 'plain.example.com')
    ]
  end

  def node2_machines
    [
      VmDouble.new(id: NODE2_VM.upcase, name: 'on-node2.example.com'),
      VmDouble.new(id: VM_WEB01, name: 'web-vm01.example.com')
    ]
  end

  # The resource with its endpoint fog and the per-node ladder resolved to
  # fakes: NODE2 answers node2_machines, NODE3 answers nothing.
  # The resource with its endpoint fog swapped, and the per-node ladder
  # overridden plainly (not stubbed): NODE2 answers node2_machines,
  # NODE3 refuses; a node nobody staged raises through.
  class CrWithNodes < ForemanHyperv::Hyperv
    attr_accessor :node_fogs

    def client_for_node(node_name)
      node_fogs.fetch(node_name.to_s.downcase) do
        raise "no fog staged for node #{node_name}"
      end
    end
  end

  def build_cr(fog, node_fogs = {})
    cr = CrWithNodes.new(name: 'test-cr', url: CR_URL, user: 'u', password: 'p')
    cr.node_fogs = node_fogs
    cr.stubs(:client).returns(fog)
    # the pipeline composes its own endpoint clients; in these faked
    # suites it must arrive at the SAME fog double (see the parallel suite for
    # the full reason). Count, order and fail-soft assertions untouched.
    cr.stubs(:fresh_endpoint_client).returns(fog)
    # the stand-alone fake now pays one gate re-ask across a pause;
    # pin the CALLS without running the clock.
    cr.stubs(:flap_pause)
    cr
  end

  def clustered_cr(nodes: %w[NODE1 NODE2 NODE3])
    endpoint = ServersDouble.new(endpoint_machines)
    fog = ClusterFogDouble.new(endpoint, nodes)
    node_fogs = {
      'node2' => ClusterFogDouble.new(ServersDouble.new(node2_machines), nodes),
      'node3' => ClusterFogDouble.new(ServersDouble.new([], raise_error: Timeout::Error), nodes)
    }
    [build_cr(fog, node_fogs), fog, node_fogs]
  end

  def listed_ids(cr)
    cr.vms.all.map { |vm| vm.id.to_s.downcase }
  end

  # A machine of the association walk: the row names the node that owns it
  # (the memo's key) and carries the fog its batch read rides. The live
  # adapters answer the per-machine fallback read.
  def assoc_machine(fog:, id: VM_WEB01, computer: HOST, live_adapters: [])
    VmDouble.new(id: id, name: 'web-vm01.example.com', computer_name: computer,
                 service: fog, network_adapters: live_adapters)
  end

  # The association tests never walk a listing: core hands each listed
  # machine to associated_host one at a time, and the batch read rides the
  # machine's own fog — the resource's own client stays untouched.
  def association_cr
    build_cr(ClusterFogDouble.new(ServersDouble.new([]), []), {})
  end

  def test_a_clustered_listing_includes_the_machines_registered_on_the_other_nodes
    cr, = clustered_cr

    ids = listed_ids(cr)

    assert_includes ids, NODE2_VM,
                    'a machine registered on NODE2 is a machine of this cluster: the endpoint node ' \
                    'cannot see it and the list used to print nothing — the operator could not tell ' \
                    '"deleted" from "owned by another node"'
    assert_includes ids, VM_WEB01, 'the endpoint keeps its own rows: the union adds, it never displaces'
    assert_includes ids, PLAIN
  end

  def test_the_join_is_by_machine_id_and_case_insensitive_and_keeps_one_row_per_machine
    cr, = clustered_cr

    ids = listed_ids(cr)

    # node2 answers the SAME machine with an upper-case GUID (the cluster
    # and WMI report ids upper-case); that is one machine, one row.
    assert_equal 1, ids.count(VM_WEB01),
                 'the same GUID with different case is one machine, not two rows'
    assert_equal [VM_WEB01, PLAIN, NODE2_VM], ids,
                 'the endpoint node reads first, then the other nodes in the order the cluster names them'
  end

  def test_a_node_that_will_not_answer_costs_its_rows_and_nothing_else
    # NODE3 raises Timeout (drained, stopped, firewall): the page still
    # lists what every answering node reported. Nodes join and leave a cluster
    # with no event Foreman is told about; a list that blanked on one dead
    # node would tell the operator the cluster is empty.
    cr, = clustered_cr

    ids = listed_ids(cr)

    assert_equal [VM_WEB01, PLAIN, NODE2_VM], ids
  end

  def test_the_endpoint_s_own_read_failing_is_still_an_error_not_a_quiet_partial_page
    endpoint = ServersDouble.new([], raise_error: Timeout::Error)
    fog = ClusterFogDouble.new(endpoint, %w[NODE1 NODE2])
    cr = build_cr(fog, 'node2' => ClusterFogDouble.new(ServersDouble.new(node2_machines), ['NODE1']))

    # The endpoint read is the read the page already makes today; its failure
    # is the failure the controller already reports. Silently answering only
    # the rows of the other nodes would print a page that looks complete
    # and is not.
    assert_raises(Timeout::Error) do
      cr.vms.all
    end
  end

  def test_a_standalone_endpoint_still_returns_the_live_fog_collection_untouched
    endpoint = ServersDouble.new(endpoint_machines)
    fog = StandaloneFogDouble.new(endpoint, [])
    cr = build_cr(fog)

    result = cr.vms

    assert_same endpoint, result,
                'the stand-alone path is untouched: the fog collection itself, no union wrapper'
    ids = listed_ids(cr)
    assert_equal [VM_WEB01, PLAIN], ids
    # The contract accounting under the gated pipeline: a cold gate pays the
    # probe ALONE — the speculative Get-VM a no-gate pipeline starts and the
    # stand-alone answer discards is never started. The only endpoint read is
    # the listing's own, and a second listing on the same instance re-reads
    # LIVE (the claim-once rule that keeps the ghost read out). One listing per
    # request (what the page actually does) reads exactly once.
    assert_equal 1, endpoint.calls
  end

  def test_the_node_the_endpoint_runs_on_is_never_read_twice
    cr, fog, node_fogs = clustered_cr
    # NODE1 is the endpoint's own node (the URL names it) and is in the
    # cluster's node list (the shape the reads answer). Reading it again
    # would cost a
    # second WinRM round trip and a second copy of every row.
    assert_includes fog.cluster_nodes.all.map(&:name), HOST.upcase

    listed_ids(cr)

    assert_not node_fogs.key?('node1'),
               'the ladder must not even be asked for the node the endpoint runs on: its rows came from ' \
               'the endpoint read'
  end

  def test_a_machine_owned_by_another_node_answers_that_node_s_own_read
    cr, = clustered_cr

    assert_includes listed_ids(cr), NODE2_VM,
                    'the union surfaces the machine the endpoint alone cannot see'

    vm = cr.client_for_node('NODE2').servers.get(NODE2_VM)

    assert_equal NODE2_VM, vm.id.to_s.downcase,
                 'every row the union prints is a machine its own node can answer for: ' \
                 'the finder reads it through that node, and a row no node answers would ' \
                 '404 the page link'
  end

  def test_each_call_reads_afresh_and_asks_each_answering_node_exactly_once
    cr, fog, node_fogs = clustered_cr

    listed_ids(cr)
    listed_ids(cr)

    assert_equal 2, fog.servers_collection.calls,
                 'the fog collection this replaces is live per call; a listing that cached across ' \
                 'calls would resurrect the deleted-machine-ghost failure this page already had once'
    assert_equal 2, node_fogs['node2'].servers_collection.calls
  end

  def test_a_clustered_machine_read_from_another_node_still_answers_the_registration_column
    # The two halves of the contract join up here: the row arrives through node2's
    # read, and the column names the cluster owner — the Computer cell says
    # NODE2 because that node answered, and the Registration cell says the
    # same thing independently because the cluster's role listing owns it.
    cr, = clustered_cr
    cr.stubs(:cluster_role_index).returns(
      NODE2_VM => RoleDoubleLike.new('NODE2'),
      VM_WEB01 => RoleDoubleLike.new('NODE2')
    )
    foreign = cr.vms.all.find { |vm| vm.id.to_s.downcase == NODE2_VM }

    registration = cr.vm_registration(foreign)

    assert_equal :clustered, registration.state
    assert_equal 'NODE2', registration.owner_node
  end

  # ---- the shape core walks ----

  def test_the_associate_action_walks_the_listing_with_each
    cr, = clustered_cr

    listed = cr.vms(eager_loading: true)

    assert_equal [VM_WEB01, PLAIN, NODE2_VM], listed.map(&:id),
                 'core walks vms with .each — the Associate VMs action iterates the listing ' \
                 'directly — and a listing without it 500s the action on every clustered resource'
  end

  def test_the_core_loading_hint_never_reaches_a_read
    cr, fog, node_fogs = clustered_cr

    cr.vms(eager_loading: true).each { |_vm| nil }

    assert_equal [{}], fog.servers_collection.filters_seen,
                 'eager_loading is a core loading hint, not a Get-VM parameter: forwarded it ' \
                 'would render as a cmdlet argument'
    assert_equal [{}], node_fogs['node2'].servers_collection.filters_seen
  end

  def test_a_standalone_listing_walks_like_the_fog_collection_it_is
    endpoint = ServersDouble.new(endpoint_machines)
    fog = StandaloneFogDouble.new(endpoint, [])
    cr = build_cr(fog)

    assert_same endpoint, cr.vms(eager_loading: true),
                'the stand-alone path is untouched: the fog collection itself, no union wrapper'
    listed = cr.vms
    ids = listed.map { |vm| vm.id.to_s.downcase }
    assert_equal [VM_WEB01, PLAIN], ids
  end

  # ---- the association match ----

  def test_a_machine_whose_only_adapter_is_unassigned_is_never_queried
    fog = ClusterFogDouble.new(ServersDouble.new([]), [],
                               adapters: [{ vm_id: VM_WEB01, mac_address: '000000000000' }])
    cr = association_cr

    cr.expects(:associate_by).never
    assert_nil cr.associated_host(assoc_machine(fog: fog)),
               'an all-zero MAC answers nil, and a nil element rides into the query as ' \
               'nics.mac IS NULL — binding an unrelated host whose primary interface has no MAC'
  end

  def test_an_unassigned_adapter_drops_out_and_the_real_one_matches
    # The cluster reports GUIDs upper-case; the grouping is case-insensitive.
    fog = ClusterFogDouble.new(ServersDouble.new([]), [],
                               adapters: [{ vm_id: VM_WEB01, mac_address: '000000000000' },
                                          { vm_id: VM_WEB01.upcase, mac_address: '00155D1A2B3C' }])
    cr = association_cr

    cr.expects(:associate_by).with('mac', [ASSOC_MAC]).returns(nil)
    cr.associated_host(assoc_machine(fog: fog))
  end

  def test_a_single_adapter_answers_a_bare_row_not_a_pair_list
    # run_cmd answers a bare Hash when one machine has one adapter: Array()
    # on it would turn the row into [[:vm_id, ...], [:mac_address, ...]] and
    # match nothing.
    fog = ClusterFogDouble.new(ServersDouble.new([]), [],
                               adapters: { vm_id: VM_WEB01, mac_address: '00155D1A2B3C' })
    cr = association_cr

    cr.expects(:associate_by).with('mac', [ASSOC_MAC]).returns(nil)
    cr.associated_host(assoc_machine(fog: fog))
  end

  def test_three_machines_on_two_nodes_cost_two_batch_reads
    endpoint_fog = ClusterFogDouble.new(ServersDouble.new([]), [HOST],
                                        adapters: [{ vm_id: VM_WEB01, mac_address: '00155D1A2B3C' }])
    node2_fog = ClusterFogDouble.new(ServersDouble.new([]), [HOST, 'NODE2'],
                                     adapters: [{ vm_id: NODE2_VM, mac_address: '00155D1A2B3D' },
                                                { vm_id: PLAIN, mac_address: '00155D1A2B3E' }])
    cr = association_cr
    cr.stubs(:associate_by)

    machines = [assoc_machine(id: NODE2_VM, computer: 'NODE2', fog: node2_fog),
                assoc_machine(id: PLAIN, computer: 'NODE2', fog: node2_fog),
                assoc_machine(id: VM_WEB01, computer: HOST, fog: endpoint_fog)]
    machines.each { |vm| cr.associated_host(vm) }

    assert_equal 1, node2_fog.adapter_reads.size,
                 'the second machine of a node rides the first machine batch: one shell per ' \
                 'node, not one per machine — the per-machine walk is 70-100 s across the WAN'
    assert_equal 1, endpoint_fog.adapter_reads.size
    assert_equal [{ all: true, computer_name: 'NODE2', _return_fields: %i[vm_id mac_address] }],
                 node2_fog.adapter_reads
  end

  def test_a_batch_that_raises_falls_back_to_the_per_machine_read
    fog = ClusterFogDouble.new(ServersDouble.new([]), [], adapter_error: SocketError)
    cr = association_cr
    vm = assoc_machine(fog: fog, live_adapters: [NicDouble.new(nil), NicDouble.new(ASSOC_MAC)])

    cr.expects(:associate_by).with('mac', [ASSOC_MAC]).returns(nil)
    assert_nil cr.associated_host(vm)

    # The failed batch is remembered: the second machine of the node reads
    # its own adapters instead of re-running the batch per machine.
    second = assoc_machine(id: PLAIN, fog: fog, live_adapters: [NicDouble.new(ASSOC_MAC)])
    cr.expects(:associate_by).with('mac', [ASSOC_MAC]).returns(nil)
    cr.associated_host(second)

    assert_equal 1, fog.adapter_reads.size
  end
end
