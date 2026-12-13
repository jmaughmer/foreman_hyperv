# frozen_string_literal: true

require 'test_helper'
require_relative '../support/winrm_budget_helper'
require_relative '../support/recording_client'

# the listing's endpoint-side reads run CONCURRENTLY, and the page
# consumes exactly what it started.
#
# The reason: the VM tab runs FIVE hops before its fan-out even begins —
# cluster probe, cluster node list, endpoint Get-VM, then the
# already-parallel other-node reads. Cold loads pay the SUM of the
# cold hops; fusing the endpoint-side hops into the fan-out window turns a
# page into its SLOWEST single hop instead.
#
# What this suite pins, in the order the claims get stronger:
#
#   1. the gate answers FIRST and the cluster's reads fly together behind it —
#      fakes count the maximum reads active at any instant and the sequential
#      ladder measures exactly 1; a cold page pays the probe RTT once, then
#      waits for its slowest chained hop;
#   2. the listing CONSUMES what it started: the node list and endpoint rows
#      come from the speculative reads (the resource's own client answers
#      ZERO remote reads for them) — no read is done twice;
#   3. the gate is the PROBE: the tri-state is answered from the probe future
#      (once), and a stand-alone endpoint pays the gate ALONE — the reads a
#      no-gate would discard never start (a failed speculative node list must
#      not warn on a resource that has no cluster);
#   4. the safety valves: non-default filters never ride a speculative read;
#      a pipeline that cannot compose degrades to today's sequential path
#      verbatim; ClusterNodeServers built directly knows nothing of the
#      pipeline; a failed probe hop is named once and the endpoint is asked
#      directly, and only a direct ask that itself raises folds to
#      stand-alone with the established text;
#   5. the unbounded Future#value pop (the page thread's wait) is only safe
#      because EVERY pipeline hop client carries the the contract WinRM waits —
#      pinned so a future wire-option change cannot silently strip them and
#      leave the hops riding the gem's own timeout guesses (what the contract
#      refused), a stalled cold hop holding a page thread past any bound
#      this plugin guarantees;
#   6. the frozen WinRM shell budget (vms_standalone: 1 shell) holds on the
#      cold stand-alone page, counted across EVERY client the page composes —
#      the probe is the WQL ledger's, and the one shell is the listing's own
#      Get-VM.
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
                   supports: true, nodes_error: nil, probe_error: nil, kill_probe: false)
      @overlap = overlap
      @machines = machines
      @node_names = node_names
      @sleep_s = sleep_s
      @supports = supports
      @nodes_error = nodes_error
      @probe_error = probe_error
      @kill_probe = kill_probe
      @probe_calls = 0
      @nodes_calls = 0
      @rows_calls = 0
      @servers = ServersCollection.new(self)
      @start_log = Queue.new
    end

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

        if @kill_probe
          # The hop thread dies between the read and its answer landing:
          # Thread#kill runs no rescue, so only what the hop does on the way
          # OUT can answer the consumer waiting on this hop's future.
          victim = Thread.current
          killer = Thread.new do
            sleep 0.05
            victim.kill
          end
          sleep 1
          killer.join
        end

        @supports
      end
    end

    def all_rows
      @rows_calls += 1
      read(:rows) { @machines }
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

  def endpoint_machines
    [VmDouble.new(id: VM_WEB01, name: 'user1.example.com'),
     VmDouble.new(id: PLAIN, name: 'plain.example.com')]
  end

  def node2_machines
    [VmDouble.new(id: NODE2_VM.upcase, name: 'on-node2.example.com')]
  end

  def build_cr(overlap:, supports: true, nodes_error: nil, probe_error: nil,
               sleep_s: 0.15, fresh_client_error: nil, kill_probe: false)
    nodes = %w[NODE1 NODE2]
    @client_fog = EndpointFog.new(overlap: overlap, machines: endpoint_machines,
                                  node_names: nodes, sleep_s: sleep_s, supports: supports,
                                  nodes_error: nodes_error, probe_error: probe_error)
    @pipeline_fog = EndpointFog.new(overlap: overlap, machines: endpoint_machines,
                                    node_names: nodes, sleep_s: sleep_s, supports: supports,
                                    nodes_error: nodes_error, probe_error: probe_error,
                                    kill_probe: kill_probe)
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

  def test_the_cold_page_pays_the_gate_first_and_the_cluster_reads_overlap
    overlap = Overlap.new
    cr = build_cr(overlap: overlap)

    ids = listed_ids(cr)

    assert_includes ids, NODE2_VM
    assert_operator overlap.max_active, :>=, 2,
                    'the node list and the endpoint rows fly together behind the gate; ' \
                    'the sequential ladder measures exactly 1 — that is the cold-hop SUM ' \
                    'the workstation user waits through'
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

  def test_the_node_list_crosses_the_future_as_plain_names
    overlap = Overlap.new
    cr = build_cr(overlap: overlap)
    pipeline = ForemanHyperv::ListingPipeline.start(cr)

    names = pipeline.take_nodes

    assert_equal %w[NODE1 NODE2], names,
                 'the nodes future carries materialized names: a lazy collection would ' \
                 'load through the closed hop client and open a shell nothing closes'
    assert names.all?(String), 'plain data crosses the future'
    assert_equal 1, @pipeline_fog.nodes_calls, 'the collection was read once, inside the hop'
  end

  # ---- 3: the gate is the probe; stand-alone is honored, not taxed ----

  def test_the_gate_is_answered_by_the_probe_future_exactly_once
    overlap = Overlap.new
    cr = build_cr(overlap: overlap)

    listed_ids(cr)

    assert_equal 1, @pipeline_fog.probe_calls,
                 'the tri-state consumes the speculative probe — it is never re-asked'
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

  def test_the_row_list_crosses_the_future_as_plain_attributes
    overlap = Overlap.new
    cr = build_cr(overlap: overlap)
    pipeline = ForemanHyperv::ListingPipeline.start(cr, verdict: true)

    rows = pipeline.take_rows

    assert_equal [VM_WEB01, PLAIN], rows.pluck(:id),
                 'the rows future carries plain attributes: a lazy collection would load through ' \
                 'the closed hop client and open a shell nothing closes'
    assert rows.all?(Hash), 'plain data crosses the future'
    assert_equal 1, @pipeline_fog.rows_calls, 'the collection was read once, inside the hop'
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

  # A fog client for the composition pin. It answers the gate (true) so all
  # three hops launch and compose, then dies on the read seams it does not
  # carry (the nodes and rows hops run into NoMethodError — exactly right:
  # this test is about the WIRE each hop client was composed with), and the
  # role lane never starts without a reader — and the futures answer
  # (complete or fail_with) either way, so no consumer can block while
  # mocha verifies the compositions.
  class PipelineHopClient
    def supports_clusters?
      true
    end

    def local_host_names
      []
    end
  end

  # The pop in ListingPipeline::Future#value carries NO timeout of its own —
  # accepted on the
  # invariant that no hop can run unbounded, because every client the pipeline
  # rides carries the the contract waits. (Queue#pop's own timeout keyword is not on
  # this runtime either — the suite's ruby is 3.0.7, the keyword is 3.2+ — so
  # even a defensive pop would be a second guess on top of the waits' one.)
  # The four clients all come through fresh_endpoint_client ->
  # fog_client_options; this pins that the wire the pipeline speculates on is
  # the SAME waited wire the sequential page dials, so the pop-site comment can
  # keep its promise and a factory that ever drops a wait fails HERE, not as
  # a page thread held past every bound this plugin guarantees (absent the
  # plugin's waits it is the gem's own 60/70 s defaults that cap such a
  # thread — held past every guarantee this file pins, but not hung forever).
  def test_every_pipeline_hop_client_carries_the_winrm_waits
    cr = ForemanHyperv::Hyperv.new(name: 'test-cr', url: CR_URL, user: 'u', password: 'p')
    composed = []
    mutex = Mutex.new
    Fog::Compute.expects(:new).times(3).with do |options|
      mutex.synchronize { composed << options }
      true
    end.returns(PipelineHopClient.new)

    pipeline = ForemanHyperv::ListingPipeline.start(cr)
    assert_not_nil pipeline, 'the pin needs the pipeline to exist at all'
    %i[take_probe take_nodes take_rows].each do |slot|
      pipeline.public_send(slot)
    rescue StandardError
      nil
    end

    assert_equal 3, composed.size,
                 'the pipeline composes one client per launched hop (probe, node list, endpoint rows)'
    composed.each_with_index do |options, hop|
      assert_equal ForemanHyperv::Hyperv::WINRM_OPERATION_TIMEOUT, options[:hyperv_operation_timeout],
                   "pipeline hop #{hop + 1} was composed without hyperv_operation_timeout"
      assert_equal ForemanHyperv::Hyperv::WINRM_RECEIVE_TIMEOUT, options[:hyperv_receive_timeout],
                   "pipeline hop #{hop + 1} was composed without hyperv_receive_timeout"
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
    %i[take_probe take_nodes take_rows].each { |slot| pipeline.public_send(slot) }

    on_request_thread = 0
    on_request_thread += 1 while (call = begin
      Timeout.timeout(0.2) { calls.pop(true) }
    rescue ThreadError, Timeout::Error
      nil
    end) && (on_request_thread += (call == request_thread_id ? 1 : 0)) == on_request_thread
    assert_equal 0, on_request_thread,
                 'no hop composition may read the endpoint names on the thread serving the page'
  end

  def test_every_hop_client_closes_on_its_own_thread_including_failing_hops
    closed = Queue.new
    client_class = Class.new do
      def initialize(closed_q, raise_on_nodes: false)
        @closed_q = closed_q
        @raise_on_nodes = raise_on_nodes
      end

      def supports_clusters?
        true
      end

      def cluster_nodes
        raise StandardError, 'boom' if @raise_on_nodes

        []
      end

      def servers
        Struct.new(:rows) { def all(_filters = {}) = rows }.new([])
      end

      def close
        @closed_q << :closed
      end
    end

    cr = ForemanHyperv::Hyperv.new(name: 'test-cr', url: CR_URL, user: 'u', password: 'p')
    cr.stubs(:fresh_endpoint_client).returns(
      client_class.new(closed),
      client_class.new(closed, raise_on_nodes: true),
      client_class.new(closed)
    )

    pipeline = ForemanHyperv::ListingPipeline.start(cr)
    assert_equal true, pipeline.take_probe
    # The gate opens the node hop; the failing hop still closes its own client
    # on the way out. The rows hop stays unopened until a consumer asks — a
    # speculative shell nothing walks is the leak this pipeline exists to kill.
    2.times { assert_equal :closed, Timeout.timeout(5) { closed.pop } }

    assert_empty pipeline.take_rows, 'the lazy rows hop answers on demand'
    assert_equal :closed, Timeout.timeout(5) { closed.pop },
                 'and the taken hop closes its own client'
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

  # ---- killed hop threads and the known verdict ----

  # Thread#kill runs no rescue on the killed thread, so a hop that dies
  # mid-read would leave its future unanswered and its consumer waiting on a
  # thread that can never answer — a wait this plugin's own waits do not
  # bound (the pin above covers slow hops, not dead ones). The assertion is
  # therefore a bounded consumer: still alive after five seconds IS the bug.
  def test_a_hop_thread_killed_mid_flight_answers_its_future_instead_of_hanging_its_consumer
    overlap = Overlap.new
    cr = build_cr(overlap: overlap, kill_probe: true)
    pipeline = ForemanHyperv::ListingPipeline.start(cr) { |_client| [] }

    consumer = Thread.new do
      pipeline.take_probe
      :answered
    rescue RuntimeError => e
      e.message
    end
    finished = consumer.join(5)
    begin
      assert finished, 'the consumer is still waiting on a hop thread that has already died'
      assert_match(/died/, consumer.value.to_s,
                   'a killed hop must arrive named, so its consumer degrades with words')
    ensure
      consumer.kill if consumer.alive?
    end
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
