# frozen_string_literal: true

require 'test_helper'

# the LAST sequential endpoint hop of the listing — the cluster role
# read the Registration column and the HA rows ask for during render — starts
# with the listing instead of following it, on the pipeline's fourth lane.
#
# The reason: the page runs the
# probe, the node list and the endpoint rows together  and THEN, at
# render, asks the resource's own client for the role index — a membership
# confirmation probe (~0.67 s warm, tens cold) plus the roles read (2.2 s
# warm). The gate that started the listing already answered the membership
# question YES seconds earlier; asking it again on the render thread is the
# last hop the workstation waits through one at a time.
#
# What this suite pins, in the order the claims get stronger:
#   1. a clustered listing's gate TRUE starts the roles read on the pipeline
#      client, and the render consumes that answer: the resource's own client
#      answers ZERO probes and ZERO role reads for the index;
#   2. the answer has LANDED by the time the listing returns — the render
#      pays no wait at all (the whole point: prefetch, not just overlap);
#   3. an empty lane is the honest "no role" index, not a fall-back trigger;
#   4. a lane that raises warns with its own words and the sequential path
#      runs VERBATIM — confirm-retry probe and read-retry read and
#      all — with the counts pinned so the fallback cannot quietly become
#      the fast path or lose its retry;
#   5. a stand-alone gate never taxes the speculative read .
class HypervRoleIndexLaneTest < ActiveSupport::TestCase
  HOST = 'node1'
  CR_URL = "http://#{HOST}:5985/wsman".freeze
  HA_VM = 'e8f37f42-11c4-4a5e-9b3a-0f2d8c1a6b77'
  NODE2_VM = '77771111-2222-3333-4444-555566667777'

  VmDouble = Struct.new(:id, :name, :path, keyword_init: true) do
    # The wire shape: the rows hop serializes inside itself, and the consumer
    # rehydrates from plain attributes.
    def attributes
      { id: id, name: name, path: path }
    end
  end
  NodeDouble = Struct.new(:name)
  # A cluster model shaped like fog's: the cache block in Hyperv#clusters
  # maps its models to attributes, and endpoint_cluster reads .name back.
  ClusterDouble = Struct.new(:id, :name, keyword_init: true) do
    def attributes
      { 'id' => id, 'name' => name }
    end
  end
  # A role as the installed fog answers it: the group name the cluster builds
  # ("Virtual Machine <name>") and the machine id it reports
  # upper-case on ClusterGroup.
  RoleDouble = Struct.new(:name, :virtual_machine_id, :owner_node, :auto_failback, keyword_init: true)

  # Rails.logger is Foreman::SilencedLogger (a SimpleDelegator over the
  # Logging gem's logger), and neither a Mocha stub on it nor one on its
  # delegate intercepts Rails.logger.warn in this harness (both were tried on
  # the CT; the generated level methods SUPER around them). The mechanism
  # that demonstrably works is a singleton redefinition of warn on the
  # delegate — record, then call the original — plus a thread-local level
  # lift so the delegator's level check cannot swallow the call first (the
  # same trick SilencedLogger#silence uses). Restored in ensure either way.
  def capture_warns
    warns = []
    outer = Rails.logger
    delegate = outer.respond_to?(:__getobj__) ? outer.__getobj__ : outer
    delegate.singleton_class.send(:alias_method, :__p33c_orig_warn__, :warn)
    delegate.singleton_class.send(:define_method, :warn) do |*args, &block|
      warns << (args.first || block&.call).to_s
      __p33c_orig_warn__(*args, &block)
    end
    previous = outer.local_level if outer.respond_to?(:local_level)
    outer.local_level = Logger::DEBUG if outer.respond_to?(:local_level=)
    yield warns
    warns
  ensure
    outer.local_level = previous if outer.respond_to?(:local_level=)
    if delegate.singleton_class.method_defined?(:__p33c_orig_warn__)
      delegate.singleton_class.send(:alias_method, :warn, :__p33c_orig_warn__)
      delegate.singleton_class.send(:remove_method, :__p33c_orig_warn__)
    end
  end

  # Overlap accounting shared by the fakes of one listing (the the contract suite's).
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

  # One fake fog answering every endpoint-side read the listing and the role
  # index touch, each call-counted: the probe, the node list, the endpoint
  # rows, the cluster collection endpoint_cluster reads, and — the subject
  # of this PR — the cluster role listing. The roles read has its OWN sleep
  # so a test can say "the lane landed while the listing still ran" without
  # racing the clock.
  class EndpointFog
    attr_reader :probe_calls, :nodes_calls, :rows_calls, :roles_calls, :role_filters

    def initialize(overlap:, machines:, node_names:, roles:, sleep_s: 0.15, roles_sleep: 0.01,
                   supports: true, roles_error: nil)
      @overlap = overlap
      @machines = machines
      @node_names = node_names
      @roles = roles
      @sleep_s = sleep_s
      @roles_sleep = roles_sleep
      @supports = supports
      @roles_error = roles_error
      @probe_calls = 0
      @nodes_calls = 0
      @rows_calls = 0
      @roles_calls = 0
      @role_filters = []
      @servers = ServersCollection.new(self)
      @clusters = [ClusterDouble.new(id: 'mock-cluster', name: 'mock-cluster')]
    end

    def servers(_attrs = {})
      @servers
    end

    # The wire shape: the seam answers a collection and the READ happens
    # inside #all — the same split the real fog collection has.
    def cluster_nodes
      NodesCollection.new(self)
    end

    def nodes_read
      @nodes_calls += 1
      read(@sleep_s) { @node_names.map { |n| NodeDouble.new(n) } }
    end

    def supports_clusters?
      @probe_calls += 1
      read(@sleep_s) { @supports }
    end

    # The model reads clusters two ways: client.clusters.all (via _clusters)
    # and client.clusters.load(cached_attribute_rows). Answer both with the
    # same set so endpoint_cluster&.name resolves to mock-cluster.
    def clusters
      ClustersCollection.new(@clusters)
    end

    def cluster_virtual_machine_roles
      RolesCollection.new(self)
    end

    def all_rows
      @rows_calls += 1
      read(@sleep_s) { @machines }
    end

    def all_roles
      @roles_calls += 1
      read(@roles_sleep) do
        raise @roles_error if @roles_error

        @roles
      end
    end

    private

    def read(seconds)
      @overlap.enter
      begin
        sleep seconds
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
        Array(rows).map { |row| VmDouble.new(id: row[:id], name: row[:name], path: row[:path]) }
      end
    end

    class RolesCollection
      def initialize(fog)
        @fog = fog
      end

      # The Index's membership walk records what it asked for: the per-group
      # owner read is skipped there, and the reads that need owners carry the
      # default — the pin tells the two paths apart.
      def all(filters = {})
        @fog.role_filters << filters
        @fog.all_roles
      end
    end

    # client.clusters.all answers models; client.clusters.load(rows) rebuilds
    # them from cached attribute hashes. endpoint_cluster reads .first.name.
    class ClustersCollection
      Loaded = Struct.new(:id, :name)

      def initialize(clusters)
        @clusters = clusters
      end

      def all(*_args)
        @clusters
      end

      def load(rows)
        rows.map { |r| Loaded.new(r[:id] || r['id'], r[:name] || r['name']) }
      end
    end
  end

  # The RESOURCE's own client and the PIPELINE's fresh clients are DISTINCT
  # fakes: every count below is a claim about which client paid the read.
  class LaneCr < ForemanHyperv::Hyperv
    attr_accessor :client_fog, :pipeline_fog, :node_fogs

    def client_for_node(node_name)
      node_fogs.fetch(node_name.to_s.downcase) do
        raise "no fog staged for node #{node_name}"
      end
    end

    def fresh_endpoint_client
      @pipeline_fog
    end
  end

  def ha_vm_role
    RoleDouble.new(name: 'Virtual Machine ha-row.example.com',
                   virtual_machine_id: HA_VM.upcase, owner_node: 'NODE1')
  end

  def ha_vm
    VmDouble.new(id: HA_VM, name: 'ha-row.example.com', path: 'C:\ClusterStorage\CSV1\ha-row.vhdx')
  end

  def build_cr(overlap:, roles: [ha_vm_role], supports: true, roles_error: nil)
    nodes = %w[NODE1 NODE2]
    machines = [VmDouble.new(id: HA_VM, name: 'ha-row.example.com'),
                VmDouble.new(id: 'cccc1111-2222-3333-4444-555566667777', name: 'plain.example.com')]
    @client_fog = EndpointFog.new(overlap: overlap, machines: machines, node_names: nodes, roles: roles,
                                  supports: supports)
    @pipeline_fog = EndpointFog.new(overlap: overlap, machines: machines, node_names: nodes, roles: roles,
                                    supports: supports, roles_error: roles_error)
    node_fogs = {
      'node2' => EndpointFog.new(overlap: overlap,
                                 machines: [VmDouble.new(id: NODE2_VM, name: 'on-node2.example.com')],
                                 node_names: nodes, roles: roles)
    }
    # caching_enabled false: core's Rails.cache is shared across tests and the
    # :clusters key is name+url scoped — a stand-alone test caching [] would
    # poison the clustered full-page test's endpoint_cluster read. The model
    # logic this suite pins is cache-independent; the fakes must be too.
    cr = LaneCr.new(name: 'test-cr', url: CR_URL, user: 'u', password: 'p', caching_enabled: false)
    cr.client_fog = @client_fog
    cr.pipeline_fog = @pipeline_fog
    cr.node_fogs = node_fogs
    cr.stubs(:client).returns(@client_fog)
    cr
  end

  setup do
    # The sync path's flap pauses really sleep ; this suite pins the
    # CALLS, never the clock.
    ForemanHyperv::Hyperv.any_instance.stubs(:flap_pause)
  end

  # ---- 1/2: the gate starts the read, the render consumes it, own client idle ----

  def test_a_clustered_listings_gate_starts_the_role_read_and_the_render_consumes_it
    overlap = Overlap.new
    cr = build_cr(overlap: overlap)

    cr.vms # the listing: pipeline starts, the gate consumes the probe -> lane starts
    index = cr.send(:cluster_role_index)

    assert_kind_of Hash, index
    assert index.key?(HA_VM), 'the page-side join finds the machine in the lane-delivered index'
    assert_equal 1, @pipeline_fog.roles_calls,
                 'the roles read happened once, on the pipeline client'
    assert_equal 0, @client_fog.roles_calls,
                 'the render consumed the lane: the resource client never re-read the roles'
    assert_equal 0, @client_fog.probe_calls,
                 'and never re-probed either: the gate that started the lane IS the membership ' \
                 'answer '
    assert_includes @pipeline_fog.role_filters, { include_owners: false },
                    'the Index walks the roles for MEMBERSHIP: the per-group owner read is skipped'
  end

  def test_the_listing_pays_nothing_for_a_registration_read_nobody_walks
    overlap = Overlap.new
    cr = build_cr(overlap: overlap)

    cr.vms.all # the FULL listing: the rows walk, the lane stays unstarted

    assert_equal 0, @pipeline_fog.roles_calls,
                 'the lazy lane: a listing that never reads registration data pays no fourth client'
  end

  def test_the_full_page_reads_the_clusters_roles_exactly_once_across_every_client
    overlap = Overlap.new
    cr = build_cr(overlap: overlap)

    ids = cr.vms.all.map { |vm| vm.id.to_s.downcase }
    registration = cr.vm_registration(ha_vm)

    assert_includes ids, NODE2_VM, 'the listing itself is unaffected'
    assert_equal :clustered, registration.state
    assert_equal 'mock-cluster', registration.cluster_name
    assert_equal 1, @pipeline_fog.roles_calls + @client_fog.roles_calls +
                    cr.node_fogs.values.sum(&:roles_calls),
                 'one role listing answers the whole page, wherever it rode'
    assert_equal 0, @client_fog.roles_calls, 'and it was never the render re-asking'
    assert_equal 0, @client_fog.probe_calls,
                 'the gate rides the pipelined probe: the resource client answers the membership ' \
                 'question zero times — the contract retired the second probe _clusters used to ' \
                 'ask by riding this confirmed answer'
    assert_equal 1, @pipeline_fog.probe_calls,
                 'and it was answered exactly once for the whole page: the role index confirmed ' \
                 'nothing again'
  end

  # ---- 3: an empty lane is an answer, not a failure ----

  def test_an_empty_lane_is_the_honest_no_role_index_not_a_fall_back_trigger
    overlap = Overlap.new
    cr = build_cr(overlap: overlap, roles: [])

    cr.vms
    index = cr.send(:cluster_role_index)

    assert_equal({}, index, 'the cluster answered and holds no roles — that is the answer')
    assert_equal 0, @client_fog.roles_calls, 'the empty answer must not trigger a second read'
    assert_equal 0, @client_fog.probe_calls, 'or a second probe'
  end

  # ---- 4: a failed lane falls back, loudly once, to the verbatim sync path ----

  def test_a_lane_that_raises_warns_once_by_name_and_the_sync_path_runs_verbatim
    overlap = Overlap.new
    cr = build_cr(overlap: overlap, roles_error: Timeout::Error)

    index = nil
    warns = capture_warns do
      cr.vms
      index = cr.send(:cluster_role_index)
    end

    assert_kind_of Hash, index
    assert index.key?(HA_VM), 'the fallback still answers the page'
    assert_equal 1, warns.count { |m| m.include?('pipelined') },
                 "the failed lane is named exactly once, before the fallback; got: #{warns.inspect}"
    assert_equal 1, @client_fog.probe_calls, 'the sequential path ran VERBATIM: the contract probe...'
    assert_equal 1, @client_fog.roles_calls, '...and the contract read-retry read, on the resource client'
    assert_includes @client_fog.role_filters, { include_owners: false },
                    'the sequential Index walk skips the owner read exactly like the lane'
  end

  # ---- 5: stand-alone is honored ----

  def test_a_stand_alone_gate_never_taxed_the_speculative_role_read
    overlap = Overlap.new
    cr = build_cr(overlap: overlap, supports: false)

    cr.vms
    index = cr.send(:cluster_role_index)

    assert_equal :not_a_cluster, index
    assert_equal 0, @pipeline_fog.roles_calls,
                 'the contract rule transplanted: an endpoint the gate disproved is never ' \
                 'dialled for cluster roles it cannot have'
  end

  # ---- 6: no pipeline, no lane: sync path untouched ----

  def test_without_a_pipeline_the_sync_path_runs_verbatim
    overlap = Overlap.new
    cr = build_cr(overlap: overlap)

    index = cr.send(:cluster_role_index)

    assert index.key?(HA_VM)
    assert_equal 1, @client_fog.probe_calls, 'confirmation probe...'
    assert_equal 1, @client_fog.roles_calls, '...and its read, exactly once each'
    assert_equal 0, @pipeline_fog.probe_calls + @pipeline_fog.nodes_calls +
                    @pipeline_fog.rows_calls + @pipeline_fog.roles_calls,
                 'no listing, no pipeline traffic at all'
  end

  # ---- 7: the lane starts on demand, gated by the confirmed verdict ----

  def test_the_role_lane_starts_on_demand_and_is_taken_once
    overlap = Overlap.new
    # The cold pipeline gates the lane on the membership answer: the take
    # waits the probe's confirmed CLUSTER verdict instead of dialling roles
    # through an unconfirmed gate. The reader is injected at construction — a
    # start with no reader allocates no slot at all.
    cr = build_cr(overlap: overlap, supports: true)
    reads = 0
    pipeline = ForemanHyperv::ListingPipeline.new(cr) do |_client|
      reads += 1
      %w[first]
    end

    assert_equal %w[first], pipeline.take_role_lane, 'the first take waits the gate, starts the lane and receives it'
    assert_nil pipeline.take_role_lane, 'the answer is claimed once; a later consumer re-reads live'

    # A re-evaluated start cannot double-dial the lane that already answered.
    pipeline.start_role_lane
    sleep 0.05
    assert_equal 1, reads, 'the re-evaluated start ran nothing'
  end
end
