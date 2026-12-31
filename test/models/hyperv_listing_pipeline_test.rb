# frozen_string_literal: true

require 'test_helper'
require_relative '../support/winrm_budget_helper'
require_relative '../support/recording_client'

# The listing facade is synchronous; BoundedFanOut is the only overlapping
# read pool. The operator-selected tradeoff gives up the old cold probe/node/
# row overlap, while the public listing, cache, fallback, and wire contracts
# remain pinned here.
#
#   1. the gate answers FIRST and bounded node fan-out overlaps behind it;
#   2. the listing consumes the facade reads exactly once, without a second
#      read through the resource's own client;
#   3. the gate is the PROBE: its tri-state is consumed once, and a stand-alone
#      endpoint pays the gate ALONE without starting discarded reads;
#   4. the safety valves cover filters, composition failure, direct
#      ClusterNodeServers use, and direct probe/role fallbacks;
#   5. every composed client carries the contract WinRM waits. There is no
#      Future pop; the synchronous WAN budget is proved separately;
#   6. the frozen WinRM shell budget (vms_standalone: 1 shell) holds on the
#      cold stand-alone page, counted across EVERY client the page composes.
class HypervListingPipelineTest < ActiveSupport::TestCase
  include WinRmBudgetHelper

  HOST = 'node1'
  CR_URL = "http://#{HOST}:5985/wsman".freeze
  VM_WEB01 = '3323c48a-a1bb-4609-b25d-b02013bc701f'
  PLAIN = 'cccc1111-2222-3333-4444-555566667777'
  NODE2_VM = '77771111-2222-3333-4444-555566667777'

  VmDouble = Struct.new(:id, :name, keyword_init: true) do
    # The wire shape: the rows hop serializes inside itself, and the consumer
    # rehydrates from plain attributes.
    def attributes
      { id: id, name: name }
    end
  end
  NodeDouble = Struct.new(:name)

  # Rails.logger is Foreman::SilencedLogger (a SimpleDelegator over the
  # Logging gem's logger), and neither a Mocha stub on it nor one on its
  # delegate intercepts Rails.logger.warn in this harness (both were tried on
  # the CT; the generated level methods SUPER around them). The mechanism
  # that demonstrably works is a singleton redefinition of warn on the
  # delegate — record, then call the original — plus a thread-local level lift
  # so the delegator's level check cannot swallow the call first (the same
  # trick SilencedLogger#silence uses). Restored in ensure either way.
  def capture_warns
    warns = []
    outer = Rails.logger
    delegate = outer.respond_to?(:__getobj__) ? outer.__getobj__ : outer
    delegate.singleton_class.send(:alias_method, :__p33b_orig_warn__, :warn)
    delegate.singleton_class.send(:define_method, :warn) do |*args, &block|
      warns << (args.first || block&.call).to_s
      __p33b_orig_warn__(*args, &block)
    end
    previous = outer.local_level if outer.respond_to?(:local_level)
    outer.local_level = Logger::DEBUG if outer.respond_to?(:local_level=)
    yield warns
    warns
  ensure
    outer.local_level = previous if outer.respond_to?(:local_level=)
    if delegate.singleton_class.method_defined?(:__p33b_orig_warn__)
      delegate.singleton_class.send(:alias_method, :warn, :__p33b_orig_warn__)
      delegate.singleton_class.send(:remove_method, :__p33b_orig_warn__)
    end
  end

  # Overlap accounting shared by the fakes of one listing (same shape as the
  # the contract suite: max active readers at any instant; sequential measures 1).
  class Overlap
    require 'monitor'
    def initialize
      @monitor = Monitor.new
      @active = 0
      @max_active = 0
    end

    def enter
      @monitor.synchronize do
        @active += 1
        @max_active = @active if @active > @max_active
      end
    end

    def exit
      @monitor.synchronize { @active -= 1 }
    end

    def max_active
      @monitor.synchronize { @max_active }
    end
  end

  # One fake fog answering the three endpoint-side reads, each tracked
  # (overlap + call counts + optional sleep/raise), plus the same per-node
  # endpoint read the the contract suite tracks.
  class EndpointFog
    attr_reader :probe_calls, :nodes_calls, :rows_calls, :start_log

    def initialize(overlap:, machines:, node_names:, sleep_s: 0.15,
                   supports: true, nodes_error: nil, probe_error: nil, kill_rows: false)
      @overlap = overlap
      @machines = machines
      @node_names = node_names
      @sleep_s = sleep_s
      @supports = supports
      @nodes_error = nodes_error
      @probe_error = probe_error
      @kill_rows = kill_rows
      @probe_calls = 0
      @nodes_calls = 0
      @rows_calls = 0
      @servers = ServersCollection.new(self)
      @start_log = Queue.new
    end

    def close; end

    def servers(_attrs = {})
      @servers
    end

    # The wire shape: the seam answers a collection and the READ happens
    # inside #all — the same split the real fog collection has, so a pin on
    # when the read runs pins the real thing.
    def cluster_nodes
      NodesCollection.new(self)
    end

    def nodes_read
      @nodes_calls += 1
      read(:nodes) do
        raise @nodes_error if @nodes_error

        @node_names.map { |n| NodeDouble.new(n) }
      end
    end

    def supports_clusters?
      @probe_calls += 1
      read(:probe) do
        raise @probe_error if @probe_error

        @supports
      end
    end

    def all_rows
      @rows_calls += 1
      read(:rows) do
        if @kill_rows
          victim = Thread.current
          killer = Thread.new do
            sleep 0.05
            victim.kill
          end
          sleep 1
          killer.join
        end
        @machines
      end
    end

    private

    def read(kind)
      @start_log << kind
      @overlap.enter
      begin
        sleep @sleep_s
        yield
      ensure
        @overlap.exit
      end
    end

    class NodesCollection
      def initialize(fog)
        @fog = fog
      end

      def all
        @fog.nodes_read
      end
    end

    class ServersCollection
      def initialize(fog)
        @fog = fog
      end

      def all(filters = {})
        raise TypeError, 'no implicit conversion of nil into Hash' if filters.nil?

        @fog.all_rows
      end

      # The consumer's rehydrate: plain attributes become the listing's rows,
      # bound to the request's own client — no remote read.
      def load(rows)
        Array(rows).map { |row| VmDouble.new(id: row[:id], name: row[:name]) }
      end
    end
  end

  # CR with the endpoint fog and the per-node ladder resolved to fakes. The
  # RESOURCE's own client and the PIPELINE's fresh clients are DISTINCT fake
  # instances: a pin on the pipeline's fog cannot pass in base code, which
  # never composes a second client.
  class PipelineCr < ForemanHyperv::Hyperv
    attr_accessor :client_fog, :pipeline_fog, :node_fogs, :fresh_client_error

    def client_for_node(node_name)
      node_fogs.fetch(node_name.to_s.downcase) do
        raise "no fog staged for node #{node_name}"
      end
    end

    def fresh_endpoint_client
      raise @fresh_client_error if @fresh_client_error

      @pipeline_fog
    end
  end

  # A node client whose close is visible to the cache's reuse predicate.
  class CloseAwareNodeFog
    attr_reader :close_count, :reads_after_close

    def initialize(machines)
      @machines = machines
      @closed = false
      @close_count = 0
      @reads_after_close = 0
    end

    def servers
      EndpointFog::ServersCollection.new(self)
    end

    def all_rows
      @reads_after_close += 1 if @closed
      raise 'closed node client reused' if @closed

      @machines
    end

    def close
      @closed = true
      @close_count += 1
    end

    def reusable?
      !@closed
    end

    def closed? = @closed
  end

  def endpoint_machines
    [VmDouble.new(id: VM_WEB01, name: 'user1.example.com'),
     VmDouble.new(id: PLAIN, name: 'plain.example.com')]
  end

  def node2_machines
    [VmDouble.new(id: NODE2_VM.upcase, name: 'on-node2.example.com')]
  end

  def build_cr(overlap:, supports: true, nodes_error: nil, probe_error: nil,
               sleep_s: 0.15, fresh_client_error: nil, kill_rows: false)
    nodes = %w[NODE1 NODE2]
    @client_fog = EndpointFog.new(overlap: overlap, machines: endpoint_machines,
                                  node_names: nodes, sleep_s: sleep_s, supports: supports,
                                  nodes_error: nodes_error, probe_error: probe_error)
    @pipeline_fog = EndpointFog.new(overlap: overlap, machines: endpoint_machines,
                                    node_names: nodes, sleep_s: sleep_s, supports: supports,
                                    nodes_error: nodes_error, probe_error: probe_error,
                                    kill_rows: kill_rows)
    node_fogs = {
      'node2' => EndpointFog.new(overlap: overlap, machines: node2_machines,
                                 node_names: nodes, sleep_s: sleep_s)
    }
    cr = PipelineCr.new(name: 'test-cr', url: CR_URL, user: 'u', password: 'p')
    cr.client_fog = @client_fog
    cr.pipeline_fog = @pipeline_fog
    cr.node_fogs = node_fogs
    cr.fresh_client_error = fresh_client_error
    cr.stubs(:client).returns(@client_fog)
    cr
  end

  def listed_ids(cr, filters = {})
    cr.vms.all(filters).map { |vm| vm.id.to_s.downcase }
  end

  # the stand-alone leg here answers the gate no, which is now
  # re-asked once across a pause; the suite stubs the pause so the doctrine
  # runs without the clock.
  setup do
    ForemanHyperv::Hyperv.any_instance.stubs(:flap_pause)
  end

  # ---- 1: the gate answers first, then the cluster reads overlap ----

  def test_the_cold_page_pays_the_gate_first_and_bounded_node_reads_overlap
    overlap = Overlap.new
    cr = build_cr(overlap: overlap)

    ids = listed_ids(cr)

    assert_includes ids, NODE2_VM
    assert_operator overlap.max_active, :>=, 2,
                    'bounded node fan-out overlaps after the synchronous gate; the old cold ' \
                    'probe/node/row overlap is the explicitly removed tradeoff'
    events = []
    events << cr.pipeline_fog.start_log.pop(true) until cr.pipeline_fog.start_log.empty?
    assert_equal :probe, events.first,
                 'the cold page pays the gate ALONE: the cluster reads chain behind its ' \
                 'CLUSTER answer instead of flying with it'
    assert_equal %i[nodes probe rows].sort, events.sort,
                 'the gate plus exactly the two chained reads ran on the hop client'
  end

  # ---- 2: the listing consumes what it started ----

  def test_the_node_list_and_endpoint_rows_are_read_once_on_the_pipeline_client
    overlap = Overlap.new
    cr = build_cr(overlap: overlap)

    listed_ids(cr)

    assert_equal 1, @pipeline_fog.nodes_calls, 'the speculative node list is the listing answer'
    assert_equal 1, @pipeline_fog.rows_calls, 'the speculative endpoint rows are the listing rows'
    assert_equal 0, @client_fog.nodes_calls,
                 'the resource client must not re-read what the pipeline already read'
    assert_equal 0, @client_fog.rows_calls, 'likewise the endpoint rows'
  end

  def test_the_machine_seam_returns_rows_and_dropped_node_metadata
    overlap = Overlap.new
    cr = build_cr(overlap: overlap)
    pipeline = ForemanHyperv::ListingPipeline.start(cr, verdict: true)

    result = pipeline.machines

    assert_equal([VM_WEB01, PLAIN, NODE2_VM], result.rows.map { |vm| vm.id.to_s.downcase })
    assert(result.rows.all?(VmDouble), 'the request client rehydrates the rows')
    assert_equal [], result.dropped_nodes
    assert_equal 1, @pipeline_fog.nodes_calls, 'the node collection was read once, inside the hop'
  end

  # ---- 3: the gate is the probe; stand-alone is honored, not taxed ----

  def test_the_gate_is_answered_by_the_probe_exactly_once
    overlap = Overlap.new
    cr = build_cr(overlap: overlap)

    listed_ids(cr)

    assert_equal 1, @pipeline_fog.probe_calls,
                 'the tri-state consumes the probe answer — it is never re-asked'
  end

  def test_a_stand_alone_endpoint_still_gets_the_untouched_collection_and_no_warns
    overlap = Overlap.new
    cr = build_cr(overlap: overlap, supports: false, nodes_error: RuntimeError)
    result = nil

    warns = capture_warns { result = cr.vms }

    assert_same @client_fog.servers, result,
                'the stand-alone answer stays the live fog collection, assert_same verbatim'
    assert_equal [], warns,
                 'a discarded speculative failure must not warn on a resource the gate ' \
                 'says has no cluster'
  end

  def test_a_failed_node_list_warns_once_with_the_established_text_when_the_gate_says_cluster
    overlap = Overlap.new
    cr = build_cr(overlap: overlap, nodes_error: RuntimeError)
    ids = nil

    warns = capture_warns { ids = listed_ids(cr) }

    assert_equal [VM_WEB01, PLAIN], ids, 'a node list that cannot answer degrades to the endpoint rows'
    assert_equal 1, warns.count { |m| m.include?('could not be read') && m.include?('test-cr') },
                 "the deferred warn fires exactly once, on consumption, with the known text; got: #{warns.inspect}"
  end

  # ---- 4: safety valves ----

  def test_non_default_filters_never_ride_a_speculative_read
    overlap = Overlap.new
    cr = build_cr(overlap: overlap)

    ids = listed_ids(cr, host: 'somewhere')

    assert_equal [VM_WEB01, PLAIN, NODE2_VM], ids, 'the union still forms from a filtered call'
    assert_equal 0, @pipeline_fog.rows_calls,
                 'the speculative rows hop never starts: a filtered listing re-reads with its own filters'
    assert_equal 1, @client_fog.rows_calls,
                 'the filtered listing re-read through the resource client, fresh'
  end

  def test_the_machine_seam_rehydrates_rows_without_a_second_read
    overlap = Overlap.new
    cr = build_cr(overlap: overlap)
    pipeline = ForemanHyperv::ListingPipeline.start(cr, verdict: true)

    result = pipeline.machines

    assert_equal([VM_WEB01, PLAIN, NODE2_VM], result.rows.map { |vm| vm.id.to_s.downcase })
    assert(result.rows.all?(VmDouble))
    assert_equal 1, @pipeline_fog.rows_calls, 'the endpoint collection was read once, inside the hop'
    assert_equal 0, @client_fog.rows_calls, 'the request client only rehydrates the answered rows'
  end

  def test_a_pipeline_that_cannot_compose_degrades_to_todays_sequential_path
    overlap = Overlap.new
    cr = build_cr(overlap: overlap, fresh_client_error: Foreman::Exception.new('the composition refused (test)'))
    ids = nil

    warns = capture_warns { ids = listed_ids(cr) }

    assert_equal [VM_WEB01, PLAIN, NODE2_VM], ids, "the answer is today's answer, verbatim"
    assert_equal 0, @pipeline_fog.probe_calls + @pipeline_fog.nodes_calls + @pipeline_fog.rows_calls,
                 'with no hop clients able to compose, the resource client answers every read'
    assert_equal 1, @client_fog.probe_calls
    assert_equal 1, @client_fog.nodes_calls
    assert_equal 1, @client_fog.rows_calls
    assert_operator warns.count { |m| m.include?('pipelined') || m.include?('listing pipeline') }, :>=, 1,
                    'the degrade is loud so the operator can see the overlap was given up'
  end

  def test_a_cluster_node_servers_built_directly_knows_nothing_of_the_pipeline
    overlap = Overlap.new
    cr = build_cr(overlap: overlap)

    ids = ForemanHyperv::ClusterNodeServers.new(cr).all.map { |vm| vm.id.to_s.downcase }

    assert_equal [VM_WEB01, PLAIN, NODE2_VM], ids
    assert_equal 0, @pipeline_fog.probe_calls + @pipeline_fog.nodes_calls + @pipeline_fog.rows_calls,
                 'direct instantiation reads exactly as the contract left it'
    assert_equal 1, @client_fog.nodes_calls
    assert_equal 1, @client_fog.rows_calls
  end

  def test_a_failing_probe_asked_directly_yes_keeps_the_cluster_page
    overlap = Overlap.new
    cr = build_cr(overlap: overlap, probe_error: Timeout::Error)
    # the failed hop is a could-not-answer, not a no. Asked directly
    # ONCE (a yes pays no re-ask), the endpoint stays a cluster and the page
    # keeps the listing it should always have had — the fold this replaces
    # cached an empty one for up to three hours (review F12).
    @client_fog.expects(:supports_clusters?).once.returns(true)
    ids = nil

    warns = capture_warns { ids = listed_ids(cr) }

    assert_includes ids, NODE2_VM, 'a probe that cannot answer is asked of the endpoint, not answered false'
    assert_equal 1, warns.count { |m| m.include?('pipelined cluster probe for test-cr failed') },
                 'the failed hop is named once with its own words'
    assert_equal 0, warns.count { |m| m.include?('cluster support for test-cr could not be read') },
                 'an answered yes is not a fold'
  end

  def test_a_failing_probe_asked_directly_answers_standalone_at_once
    overlap = Overlap.new
    cr = build_cr(overlap: overlap, probe_error: Timeout::Error)
    # The new doctrine (see HypervClusterCacheFlapTest): a CONFIRMED no from
    # the direct ask is the verdict at once — fog's tri-state probe owns the
    # flap discrimination, so the gate re-probes nothing in-request.
    @client_fog.expects(:supports_clusters?).once.returns(false)
    result = nil

    warns = capture_warns { result = cr.vms }

    assert_same @client_fog.servers, result,
                'asked directly, one confirmed no is the stand-alone page, unchanged'
    assert_equal 1, warns.count { |m| m.include?('pipelined cluster probe for test-cr failed') },
                 'the failed hop is named even when the direct ask resolves it'
  end

  def test_a_failing_probe_asked_directly_and_raising_folds_to_standalone_as_today
    overlap = Overlap.new
    # Both the hop and the thread's own first ask raise (build_cr gives both
    # fogs the probe error), so there is no re-ask at all: fog outside its
    # swallow-everything contract keeps the established fold and the
    # established words.
    cr = build_cr(overlap: overlap, probe_error: Timeout::Error)
    result = nil

    warns = capture_warns { result = cr.vms }

    assert_same @client_fog.servers, result,
                'an ask that RAISES is fog outside the contract — the established fold'
    assert_equal 1, warns.count { |m| m.include?('pipelined cluster probe for test-cr failed') },
                 'the failed hop is named with its own words'
    assert_equal 1, warns.count { |m| m.include?('cluster support for test-cr could not be read') },
                 'the established words still close the raise leg'
  end

  # The in-request RE-ASK leg this file used to pin is gone by design: the
  # gate accepts a confirmed no at once (HypervClusterCacheFlapTest owns that
  # doctrine), so the only direct legs left are the answered no — pinned
  # above — and the raise — pinned by the test above.

  # ---- 5: the unbounded pop has a bounded reason (review observation 3) ----

  # A fog client for the composition pin. It answers the gate (true), then
  # dies on read seams it does not carry. The test pins the WIRE of the shared
  # request client, the row-worker client, and the rehydration client; every
  # synchronous read completes or raises without leaving a consumer blocked.
  class PipelineHopClient
    def supports_clusters?
      true
    end

    def local_host_names
      []
    end
  end

  # Every client composed by the facade or its row worker carries the contract
  # WinRM waits. The request client is shared by the gate and node discovery;
  # the row worker owns and closes its own client, and rehydration uses the
  # resource client. This pins the wire without retaining a Future pop.
  def test_every_pipeline_client_carries_the_winrm_waits
    cr = ForemanHyperv::Hyperv.new(name: 'test-cr', url: CR_URL, user: 'u', password: 'p')
    composed = []
    mutex = Mutex.new
    Fog::Compute.expects(:new).times(3).with do |options|
      mutex.synchronize { composed << options }
      true
    end.returns(PipelineHopClient.new)

    pipeline = ForemanHyperv::ListingPipeline.start(cr)
    assert_not_nil pipeline, 'the pin needs the pipeline to exist at all'
    [pipeline.method(:endpoint_probe), pipeline.method(:machines)].each do |read|
      read.call
    rescue StandardError
      nil
    end

    assert_equal 3, composed.size,
                 'the shared request client, the row worker client, and the rehydration client'
    composed.each_with_index do |options, hop|
      assert_equal ForemanHyperv::Hyperv::WINRM_OPERATION_TIMEOUT, options[:hyperv_operation_timeout],
                   "pipeline client #{hop + 1} was composed without hyperv_operation_timeout"
      assert_equal ForemanHyperv::Hyperv::WINRM_RECEIVE_TIMEOUT, options[:hyperv_receive_timeout],
                   "pipeline client #{hop + 1} was composed without hyperv_receive_timeout"
    end
  end

  # W1: composing a client reads NOTHING beyond the wire options. The
  # endpoint's self-reported names used to be pulled eagerly on every
  # composition — three extra discovery dials per page before the first hop
  # even started. They are read lazily now, by the one consumer that asks
  # (Hyperv#endpoint_serves_node?) and only after the free URL rule missed.
  class NameReadRecorder
    attr_reader :calls

    def initialize(calls)
      @calls = calls
    end

    def local_host_names
      @calls << Thread.current.object_id
      []
    end

    # The reads the pipeline hops actually run, answered so the pin exercises
    # the real hop bodies rather than dying on a missing seam.
    def supports_clusters?
      true
    end

    def cluster_nodes
      Struct.new(:rows) { def all = rows }.new([])
    end

    def servers
      Struct.new(:rows) { def all(_filters = {}) = rows }.new([])
    end

    def close; end
  end

  def test_composing_a_client_reads_no_self_reported_names
    calls = Queue.new
    cr = ForemanHyperv::Hyperv.new(name: 'test-cr', url: CR_URL, user: 'u', password: 'p')
    Fog::Compute.expects(:new).twice.returns(NameReadRecorder.new(calls))

    cr.send(:fresh_endpoint_client)
    cr.send(:client)

    assert_equal 0, calls.size, 'fresh_endpoint_client must not read the endpoint names'
    assert_equal 0, calls.size, 'the resource client must not read the endpoint names either'
  end

  def test_the_listing_pipeline_makes_no_name_reads_on_the_request_thread
    request_thread_id = Thread.current.object_id
    calls = Queue.new
    clients = 3.times.map { NameReadRecorder.new(calls) }
    cr = ForemanHyperv::Hyperv.new(name: 'test-cr', url: CR_URL, user: 'u', password: 'p')
    cr.stubs(:fresh_endpoint_client).returns(*clients)

    pipeline = ForemanHyperv::ListingPipeline.start(cr)
    assert_not_nil pipeline, 'the pin needs the pipeline to exist at all'
    [pipeline.method(:endpoint_probe), pipeline.method(:machines)].each(&:call)

    on_request_thread = 0
    on_request_thread += 1 while (call = begin
      Timeout.timeout(0.2) { calls.pop(true) }
    rescue ThreadError, Timeout::Error
      nil
    end) && (on_request_thread += (call == request_thread_id ? 1 : 0)) == on_request_thread
    assert_equal 0, on_request_thread,
                 'no hop composition may read the endpoint names on the thread serving the page'
  end

  def pipeline_closure_client_class
    Class.new do
      def initialize(closed_q, raise_on_nodes: false)
        @closed_q = closed_q
        @raise_on_nodes = raise_on_nodes
      end

      def supports_clusters?
        true
      end

      def cluster_nodes
        raise StandardError, 'boom' if @raise_on_nodes

        [Struct.new(:name).new('node1')]
      end

      def servers
        Struct.new(:rows) do
          def all(_filters = {}) = rows
          def load(rows) = rows
        end.new([])
      end

      def close
        @closed_q << [object_id, Thread.current.object_id]
      end
    end
  end

  def test_every_pipeline_client_closes_on_its_own_thread_including_failing_hops
    closed = Queue.new
    client_class = pipeline_closure_client_class

    resource_client = client_class.new(closed)
    request_client = client_class.new(closed, raise_on_nodes: true)
    row_client = client_class.new(closed)
    cr = PipelineCr.new(name: 'test-cr', url: CR_URL, user: 'u', password: 'p')
    cr.stubs(:cached_cluster_verdict).returns(true)
    cr.stubs(:client).returns(resource_client)
    cr.stubs(:endpoint_serves_node?).returns(true)
    cr.stubs(:fresh_endpoint_client).returns(request_client, row_client, client_class.new(closed))

    assert_empty cr.vms.all.to_a, 'the public listing answers through its live fallback'
    ForemanHyperv::ClientRegistry.close_all

    events = []
    events << closed.pop(true) until closed.empty?
    request_thread = Thread.current.object_id
    row_close = events.find { |client_id, _thread| client_id == row_client.object_id }
    assert row_close, 'the row client did not close'
    assert_not_equal request_thread, row_close[1], 'the row client closes on its fan-out worker'

    request_close = events.find { |client_id, _thread| client_id == request_client.object_id }
    assert request_close, 'the request client did not close'
    assert_equal request_thread, request_close[1], 'the request client closes at executor completion'
  end

  def test_a_later_filter_does_not_reuse_a_closed_worker_node_client
    overlap = Overlap.new
    request_fog = EndpointFog.new(overlap: overlap, machines: endpoint_machines,
                                  node_names: %w[NODE2], sleep_s: 0)
    resource_fog = EndpointFog.new(overlap: overlap, machines: endpoint_machines,
                                   node_names: [], sleep_s: 0)
    first_node = CloseAwareNodeFog.new(node2_machines)
    second_node = CloseAwareNodeFog.new(node2_machines)
    cr = ForemanHyperv::Hyperv.new(name: 'test-cr', url: CR_URL, user: 'u', password: 'p')
    cr.stubs(:fresh_endpoint_client).returns(request_fog)
    cr.stubs(:client).returns(resource_fog)
    cr.node_routing.stubs(:discovered_address).returns('node2')
    cr.stubs(:session_pool_key).returns('t10-node-lifecycle')
    cr.stubs(:endpoint_serves_node?).returns(false)
    ForemanHyperv::ClientPool.stubs(:pooled?).returns(false)
    Fog::Compute.expects(:new).twice.returns(first_node, second_node)

    pipeline = ForemanHyperv::ListingPipeline.start(cr, verdict: true)
    listing = ForemanHyperv::ClusterNodeServers.new(cr, pipeline: pipeline)
    first_ids = listing.all(host: 'first').map { |vm| vm.id.to_s.downcase }
    second_ids = listing.all(host: 'second').map { |vm| vm.id.to_s.downcase }

    assert_includes first_ids, NODE2_VM
    assert_includes second_ids, NODE2_VM
    assert_equal 1, first_node.close_count
    assert_equal 0, first_node.reads_after_close
    assert_equal 0, second_node.reads_after_close
  end

  def test_kill_at_row_client_factory_return_closes_the_owned_client
    overlap = Overlap.new
    row_client = CloseAwareNodeFog.new(endpoint_machines)
    factory_return = Queue.new
    release_factory = Queue.new
    # The request client answers node discovery; only the row worker's own
    # client goes through the kill-at-factory-return dance.
    request_fog = EndpointFog.new(overlap: overlap, machines: endpoint_machines,
                                  node_names: %w[node1], sleep_s: 0)
    resource_fog = EndpointFog.new(overlap: overlap, machines: endpoint_machines,
                                   node_names: [], sleep_s: 0)
    cr = ForemanHyperv::Hyperv.new(name: 'test-cr', url: CR_URL, user: 'u', password: 'p')
    cr.stubs(:client).returns(resource_fog)
    cr.stubs(:endpoint_serves_node?).returns(true)
    compositions = 0
    cr.define_singleton_method(:fresh_endpoint_client) do
      compositions += 1
      if compositions == 1
        request_fog
      else
        factory_return << Thread.current
        release_factory.pop
        row_client
      end
    end
    killer = Thread.new do
      worker = factory_return.pop
      worker.kill
      release_factory << true
    end
    pipeline = ForemanHyperv::ListingPipeline.start(cr, verdict: true)

    error = assert_raises(RuntimeError) do
      Timeout.timeout(5) { pipeline.machines }
    end

    assert_match(/died/, error.message)
    assert_equal 1, row_client.close_count
  ensure
    killer&.kill
    killer&.join
  end

  # The close of the row client is a network call. Ruby's Timeout runs a timer thread for it and
  # kills that thread when the call ends; under an interrupt mask the kill never lands, and the
  # listing hangs for the whole HTTP timeout.
  def test_the_row_client_closes_outside_an_interrupt_mask
    timer_ended = nil
    cr = row_client_cr do
      timer = Thread.new { sleep }
      Thread.pass until timer.stop?
      timer.kill
      timer_ended = !timer.join(2).nil?
    end

    ForemanHyperv::ListingPipeline.start(cr, verdict: true).machines

    assert timer_ended, 'a thread started during the close could not be ended'
  end

  def test_a_kill_during_the_close_leaves_the_client_to_the_executor
    closes = 0
    cr = row_client_cr do
      closes += 1
      if closes == 1
        Thread.current.kill
        sleep
      end
    end

    assert_raises(RuntimeError) do
      Timeout.timeout(5) { ForemanHyperv::ListingPipeline.start(cr, verdict: true).machines }
    end

    assert_equal 2, closes, 'the executor closes what the killed worker could not'
  end

  def row_client_cr(&on_close)
    overlap = Overlap.new
    row_client = EndpointFog.new(overlap: overlap, machines: endpoint_machines, node_names: [], sleep_s: 0)
    row_client.define_singleton_method(:close, &on_close)
    request_fog = EndpointFog.new(overlap: overlap, machines: endpoint_machines, node_names: %w[node1], sleep_s: 0)
    resource_fog = EndpointFog.new(overlap: overlap, machines: endpoint_machines, node_names: [], sleep_s: 0)
    cr = ForemanHyperv::Hyperv.new(name: 'test-cr', url: CR_URL, user: 'u', password: 'p')
    cr.stubs(client: resource_fog, endpoint_serves_node?: true)
    cr.stubs(:fresh_endpoint_client).returns(request_fog, row_client)
    cr
  end

  # ---- 6: the frozen wire budget ----

  # The stand-alone page's wire budget: the gate is a WQL read (fog's
  # supports_clusters? runs it — root/mscluster), and the ONE shell is the
  # listing's own Get-VM. Counted across EVERY client the page composes —
  # the pipeline's hop clients and the resource's own — because the budget is
  # the endpoint's, not one connection's. The gated design is what keeps this
  # at one: a no-gate pipeline starts the speculative Get-VM the stand-alone
  # answer discards, and that second shell rides into the budget unearned.
  def test_the_standalone_page_stays_inside_the_frozen_shell_budget
    recorder = TestSupport::RecordingFogDouble.new(
      supports_clusters?: false,
      servers: TestSupport::FogCollection.new(endpoint_machines)
    )
    cr = PipelineCr.new(name: 'test-cr', url: CR_URL, user: 'u', password: 'p')
    cr.client_fog = recorder
    cr.pipeline_fog = recorder
    cr.stubs(:client).returns(recorder)

    assert_max_winrm_calls(recorder, **BUDGETS[:vms_standalone], max_wql: 1) do
      cr.vms.all
    end
  end

  # ---- killed bounded workers and the known verdict ----

  # Thread#kill runs no rescue on the killed worker. The public listing must
  # still finish with the worker death named as an exception rather than
  # leaving a consumer blocked.
  def test_a_bounded_worker_killed_mid_flight_reaches_the_public_listing_as_a_named_error
    overlap = Overlap.new
    cr = build_cr(overlap: overlap, kill_rows: true)

    error = assert_raises(RuntimeError) do
      Timeout.timeout(5) { listed_ids(cr) }
    end

    assert_match(/died/, error.message)
  end

  # The listing of an endpoint already KNOWN to stand alone asks no cluster
  # read at all: no pipeline, no speculative thread, no composed client — the
  # bare fog collection on the resource's own client, verbatim.
  def test_a_standalone_endpoint_known_before_the_listing_starts_no_cluster_reads
    overlap = Overlap.new
    cr = build_cr(overlap: overlap)
    cr.stubs(:cached_cluster_verdict).returns(false)

    listing = cr.vms

    assert_same cr.client_fog.servers, listing,
                'a known stand-alone endpoint gets the bare fog collection'
    assert_equal 0, cr.pipeline_fog.probe_calls
  end

  # A known CLUSTER verdict must not cost the page its overlap: the
  # speculative node list and endpoint rows are exactly what the cluster
  # listing is about.
  def test_a_cluster_verdict_known_before_the_listing_still_starts_the_overlap
    overlap = Overlap.new
    cr = build_cr(overlap: overlap)
    cr.stubs(:cached_cluster_verdict).returns(true)

    ids = cr.vms.all.map { |vm| vm.id.to_s.downcase }

    assert_includes ids, NODE2_VM
    assert_operator overlap.max_active, :>=, 2, 'the endpoint-side reads still overlap'
  end
end
