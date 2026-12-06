# frozen_string_literal: true

require 'test_helper'

# the contract (review F11): one canonical rule answers "is this cluster node the
# machine behind this compute-resource URL?" — the endpoint's SELF-REPORTED
# names (fog answers them from the contract) first, the URL host and its first
# label always as the fallback. Before this PR the bootdisk ride and the
# owner-node read compared the URL host's first label (so an IP endpoint
# answers '10' for any node) and the cluster listing compared the URL host
# exactly, without even that rule — both missed the endpoint's own node on
# IP and CNAME URLs, live in production at the time this was written.
#
# The names are READ lazily and dialed at most once: no ENDPOINT client is
# composed for the question, and the self-report read rides the resource's
# OWN client only after the free URL rule missed (a node client's report
# names that node and may never answer for the endpoint). The read notes, so
# a page asking the question a hundred times pays the one discovery read on
# the miss — never a fresh client per miss.
class HypervEndpointIdentityTest < ActiveSupport::TestCase
  IP_URL = 'http://192.0.2.5:5985/wsman'
  NAMES = ['node1', 'node1.lab.example'].freeze

  # A fog from it carries what the endpoint reported for itself.
  class ReportingFog
    attr_reader :local_host_names

    def initialize(names)
      @local_host_names = names.freeze
    end
  end

  # A fog before the self-report vocabulary does not exist on it.
  SilentFog = Class.new

  def build_cr(url: IP_URL)
    ForemanHyperv::Hyperv.new(name: 'test-cr', url: url, user: 'u', password: 'p')
  end

  # mocha 2.x ignores blocks given to stubs, so Fog::Compute.new is replaced
  # by a singleton recorder answering from a queue and restored in teardown.
  # The recorder's method body runs with SELF on Fog::Compute, so everything
  # it touches is a closure local, never an @ivar of this test.
  def stage_compositions(*fogs)
    composed = []
    queue = fogs.dup
    @original_new = Fog::Compute.method(:new)
    Fog::Compute.define_singleton_method(:new) do |opts = {}|
      fog = queue.shift or raise "no fog staged for #{opts[:hyperv_endpoint]}"
      composed << fog
      fog
    end
  end

  def teardown
    Fog::Compute.singleton_class.send(:remove_method, :new) if @original_new
    @original_new = nil
  end

  def serves?(cr, node)
    cr.send(:endpoint_serves_node?, node)
  end

  # --- the canonical rule ---------------------------------------------------

  def test_the_names_the_endpoint_reported_match_where_the_ip_url_misses
    cr = build_cr
    cr.stubs(:cluster_endpoint?).returns(false)
    stage_compositions(ReportingFog.new(NAMES))
    cr.send(:client)

    assert serves?(cr, 'NODE1'), 'the NETBIOS name the machine itself answered must match over an IP URL'
    assert serves?(cr, 'node1.lab.example'), 'the machine’s own FQDN is its name too'
  end

  def test_a_cluster_endpoint_never_takes_a_self_reported_name_as_identity
    # Measured on a live cluster: the VIP answers the names of whichever node
    # hosts the listener — a name that drifts with failover. Only the URL
    # rule identifies a cluster endpoint; a routed read keeps its route.
    cr = build_cr
    cr.stubs(:cluster_endpoint?).returns(true)
    stage_compositions(ReportingFog.new(NAMES))
    cr.send(:client)

    assert_not serves?(cr, 'NODE1'), 'the node hosting the listener is not the endpoint'
    assert_not serves?(cr, 'node1.lab.example'), 'its FQDN is not the endpoint either'
    assert serves?(cr, '192.0.2.5'), 'the URL rule stays open to a cluster endpoint'
    assert_nil cr.instance_variable_get(:@endpoint_self_names),
               'the gated miss never reads the names a cluster endpoint cannot answer with'
  end

  def test_the_url_rule_still_answers_beside_the_reported_names
    cr = build_cr
    stage_compositions(ReportingFog.new(NAMES))
    cr.send(:client)

    assert serves?(cr, '192.0.2.5'), 'the URL host itself keeps matching exactly as before'
    assert serves?(cr, '  node1  '), 'surrounding whitespace is stripped before matching'
    assert_not serves?(cr, 'NODE2'), 'a node nobody reported is not the endpoint'
    assert_not serves?(cr, ''), 'the blank name answers false'
    assert_not serves?(cr, nil), 'nil answers false'
  end

  def test_an_old_fog_keeps_exactly_the_url_rule
    cr = build_cr
    stage_compositions(SilentFog.new)
    cr.send(:client)

    assert_nil cr.instance_variable_get(:@endpoint_self_names), 'a fog with no self-report vocabulary leaves no note'
    assert_not serves?(cr, 'NODE1'),
               'with old fog the IP miss is kept — the capability gate degrades, it does not guess'
    assert_not serves?(cr, '192'),
               'an IPv4 endpoint has no first label to skip to — the refusal IS the URL rule'
    assert serves?(cr, '192.0.2.5'), 'the whole URL host matches, as it did'
  end

  def test_a_report_of_no_names_leaves_the_rule_on_the_url
    # A fog that carries the vocabulary but learned nothing (discovery
    # failed): the note is not written and the answer is the URL rule alone.
    # (The no-vocabulary-at-all leg is SilentFog, pinned above.)
    cr = build_cr
    stage_compositions(ReportingFog.new([]))
    cr.send(:client)

    assert_nil cr.instance_variable_get(:@endpoint_self_names), 'the empty report notes nothing'
    assert_not serves?(cr, 'NODE1')
  end

  def test_the_free_url_rule_answers_without_dialing_and_a_miss_dials_once
    # The URL hit composes nothing. Only a miss reads the names, and it reads
    # them through the resource's own client — once, because the read notes.
    compositions = 0
    @original_new = Fog::Compute.method(:new)
    Fog::Compute.define_singleton_method(:new) do |_opts = {}|
      compositions += 1
      ReportingFog.new(NAMES)
    end
    cr = build_cr

    assert serves?(cr, '192.0.2.5'), 'the URL hit answers from the URL alone'
    assert_equal 0, compositions, 'the free rule composed no client to answer'

    assert serves?(cr, 'NODE1'), 'the miss falls back to the endpoint self-report'
    assert_equal 1, compositions, 'the miss reads through the resource client, once'

    assert serves?(cr, 'node1.lab.example')
    assert_equal 1, compositions, 'the read is noted: later misses never dial again'
    assert_not serves?(cr, 'NODE2')
    assert_equal 1, compositions
  end

  def test_a_pipeline_backed_listing_learns_the_names_from_the_resource_read
    # The pipeline's fresh copies compose name-free (pinned in
    # HypervListingPipelineTest); the identity question is still answered —
    # through the resource's own client, on the miss, once.
    cr = build_cr
    stage_compositions(ReportingFog.new(NAMES), ReportingFog.new(NAMES))

    cr.send(:fresh_endpoint_client)
    assert_nil cr.instance_variable_get(:@endpoint_self_names), 'the fresh copy notes nothing'

    assert serves?(cr, 'NODE1'), 'the endpoint is still recognized after a pipeline composed a copy'
  end

  def test_a_node_client_composition_is_not_an_endpoint_report
    cr = build_cr
    endpoint_fog = ReportingFog.new(NAMES)
    node_fog = ReportingFog.new(['node2'])
    stage_compositions(endpoint_fog, node_fog)
    cr.send(:client)
    cr.stubs(:node_endpoint).returns('http://192.0.2.9:5985/wsman')

    cr.send(:client_for_node, 'NODE2')

    assert serves?(cr, 'NODE1'), 'the endpoint read rides the endpoint client'
    assert_equal NAMES, cr.instance_variable_get(:@endpoint_self_names),
                 'a node client’s self-report names that node, never the endpoint'
    assert_not serves?(cr, 'NODE2'), 'the endpoint does not serve a node only a NODE client reported'
  end

  # --- the listing consumer (the double-dial F11 names) ---------------------

  VmDouble = Struct.new(:id, :name, keyword_init: true)
  NodeDouble = Struct.new(:name)

  class ServersCounter
    attr_reader :calls

    def initialize(machines)
      @machines = machines
      @calls = 0
    end

    def all(_filters = {})
      @calls += 1
      @machines
    end
  end

  class EndpointCounterFog
    attr_reader :servers_collection, :local_host_names

    def initialize(servers, node_names, names: nil)
      @servers_collection = servers
      @nodes = node_names.map { |n| NodeDouble.new(n) }
      @local_host_names = names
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
  end

  class ListingCr < ForemanHyperv::Hyperv
    attr_accessor :node_fogs

    def client_for_node(node_name)
      node_fogs.fetch(node_name.to_s.strip.downcase) do
        raise "no fog staged for node #{node_name}"
      end
    end
  end

  ENDPOINT_VM = '11111111-1111-1111-1111-111111111111'
  NODE2_VM = '22222222-2222-2222-2222-222222222222'

  # IP URL; the endpoint fog answers names only when the caller asks for a
  # the contract endpoint. Each node's ladder entry is a fog whose servers counter
  # records every read.
  def build_listing_cr(endpoint_names:, url: IP_URL)
    endpoint_servers = ServersCounter.new([VmDouble.new(id: ENDPOINT_VM, name: 'a.example')])
    node1 = EndpointCounterFog.new(
      ServersCounter.new([VmDouble.new(id: ENDPOINT_VM, name: 'a.example')]), [], names: nil
    )
    node2 = EndpointCounterFog.new(
      ServersCounter.new([VmDouble.new(id: NODE2_VM, name: 'b.example')]), [], names: nil
    )
    fog = EndpointCounterFog.new(endpoint_servers, %w[NODE1 NODE2], names: endpoint_names)
    stage_compositions(fog)
    cr = ListingCr.new(name: 'test-cr', url: url, user: 'u', password: 'p')
    cr.node_fogs = { 'node1' => node1, 'node2' => node2 }
    [cr, endpoint_servers, node1, node2]
  end

  def listing_ids(rows)
    rows.map(&:id).sort
  end

  def test_a_cluster_endpoint_dials_every_node_though_it_reports_names
    # The endpoint fog here answers supports_clusters?, so the gate closes
    # the self-report leg: the names belong to whichever node hosts the
    # listener, and the listing reads every node rather than skipping one
    # whose identity the endpoint cannot hold.
    cr, endpoint_servers, node1, node2 = build_listing_cr(endpoint_names: NAMES)

    rows = ForemanHyperv::ClusterNodeServers.new(cr).all({})

    assert_equal 1, endpoint_servers.calls, 'the endpoint is read exactly once'
    assert_equal 1, node1.servers_collection.calls,
                 'the node hosting the listener is a node like any other to a cluster endpoint'
    assert_equal 1, node2.servers_collection.calls, 'the other node is read'
    assert_equal [ENDPOINT_VM, NODE2_VM], listing_ids(rows), 'the union keeps each machine once'
  end

  def test_a_node_addressed_endpoint_still_skips_its_own_node
    # The listing's skip survives on the URL rule: a resource addressed at
    # the node itself never reads that node twice, name report or not.
    cr, endpoint_servers, node1, node2 =
      build_listing_cr(endpoint_names: nil, url: 'http://node1.lab.example:5985/wsman')

    rows = ForemanHyperv::ClusterNodeServers.new(cr).all({})

    assert_equal 1, endpoint_servers.calls
    assert_equal 0, node1.servers_collection.calls,
                 'the URL names this endpoint, so its node is not dialed a second time'
    assert_equal 1, node2.servers_collection.calls
    assert_equal [ENDPOINT_VM, NODE2_VM], listing_ids(rows)
  end

  def test_the_listing_degrades_to_the_url_rule_when_fog_reports_no_names
    # A fog that answers local_host_names with nothing (the no-method-at-all
    # leg is SilentFog, pinned above) reads every node — the same shape the
    # cluster gate gives, reached by silence instead of by verdict.
    cr, endpoint_servers, node1, node2 = build_listing_cr(endpoint_names: nil)

    rows = ForemanHyperv::ClusterNodeServers.new(cr).all({})

    assert_equal 1, endpoint_servers.calls
    assert_equal 1, node1.servers_collection.calls,
                 'silence on the name report dials every node, as the cluster verdict does'
    assert_equal 1, node2.servers_collection.calls
    assert_equal [ENDPOINT_VM, NODE2_VM], listing_ids(rows)
  end

  # The compound destroy pre-flight carries the checkpoint probe as a bare
  # PowerShell statement — the raw script's quotes are correct there. The
  # gsub-escape this probe once carried produced a backslash-quoted string,
  # which PowerShell reads as a stray command: a machine WITH checkpoints
  # answered UNKNOWN instead of PRESENT:N, and the destroy refusal named the
  # wrong remedy for exactly the case the refusal exists for.
  def test_the_compound_script_carries_the_checkpoint_probe_without_escaped_quotes
    cr = build_cr
    script = cr.send(:cluster_service_read_script, vm_id: 'e8f37f42-11c4-4a5e-9b3a-0f2d8c1a6b77')

    assert_not_includes script, '\"'
    assert_includes script, '"PRESENT:$($hvSnaps.Count)"'
    assert_includes script, '$ForemanHypervServiceRead.checkpoints = try {'
  end
end
