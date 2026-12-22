# frozen_string_literal: true

require 'test_helper'
require 'active_support/test_case'

# the machine form's cluster/computer listing. cluster_backed_hosts is
# the listing the form leans on, and its per-node detail read must go through
# the SAME per-node client (client_for_node) every other node operation
# uses: fog's exact_host_connection capability refuses to dial any name the
# compute resource's own client has not already spoken to, so a node.host read
# rides the resource client and refuses EVERY non-endpoint node — not because
# WinRM is down there, but because the plugin itself refuses to point its
# credentials at a host it did not compose. The first clustered
# machine driven through the host form met exactly this: the VM tab died on
# `Refusing to connect to "node2"`, the Cluster and Computer selects
# vanished with it, and the submitted machine carried no cluster_name.
# A node that is genuinely unreachable must still stay in the listing with
# only its name — the form lists the cluster's nodes whatever one of them is
# doing — but that rescue is for a real failure, not for the plugin's own
# routing.
#
# The per-node Get-VMHost reports ride the inventory cache and a bounded fan
# out: core renders the form through test_connection and this listing on every
# page, and a serialized cold shell per node outran the 60 s proxy budget on
# the WAN link.
ENV['RAILS_ENV'] = 'test'
unless defined?(FOREMAN_BOOT)
  FOREMAN_BOOT = [
    File.expand_path('../../config/environment.rb', __dir__),
    File.expand_path('../../../config/environment.rb', __dir__),
    File.expand_path('../../../../config/environment.rb', __dir__)
  ].find { |path| File.exist?(path) }
end
require FOREMAN_BOOT if FOREMAN_BOOT && !(defined?(Rails) && Rails.application)

require 'fog/hyperv' if FOREMAN_BOOT || (defined?(Rails) && Rails.application)

class HypervClusterBackedHostsTest < ActiveSupport::TestCase
  alias assert_not refute

  CR_URL = 'http://node1.example.com:5985/wsman'

  # A cluster node exactly as fog hands it over. #host is the fog read that
  # dials the node THROUGH THE CLIENT THAT OWNS THE CLUSTER READ — the
  # resource's own client — and under exact_host_connection that is the one
  # door a non-endpoint node cannot open; the refusal below is the production
  # text, verbatim in shape (the winrm builder's refuse_unknown_host).
  class FakeNode
    attr_reader :name, :host_calls

    def initialize(name)
      @name = name
      @host_calls = 0
    end

    def host
      @host_calls += 1
      raise Fog::Hyperv::Errors::PSError.new(
        Fog::Hyperv::Utils::Winrm::LocalExecOutput.new(
          '',
          "Refusing to connect to #{name.downcase.inspect}: it is neither the configured endpoint, nor one " \
          'of the names registered for it, nor a node under either.',
          1
        ),
        'When connecting to a host outside the configured endpoint set'
      )
    end
  end

  FakeHost = Struct.new(:name, :attributes)
  FakeSwitch = Struct.new(:attributes)
  FakeSwitchRead = Struct.new(:name, :id)

  # A node's Get-VMHost that also answers its switches — the piggyback's read
  # rides the node's own client, counting every walk.
  class FakeSwitchHost
    attr_reader :name, :attributes, :switch_calls

    def initialize(name, attributes, switch_models)
      @name = name
      @attributes = attributes
      @switch_models = switch_models
      @switch_calls = 0
    end

    def switches
      @switch_calls += 1
      Struct.new(:models) { def all = models }.new(@switch_models)
    end
  end

  # The per-node fog client: its endpoint IS the node, so hosts.first is that
  # node's Get-VMHost and the set check passes by construction. new is the
  # cached-attributes rebuild — fog-core's Collection#new binds the rebuilt
  # host to the client it came from, so the rebuild stays node-routed.
  class FakeNodeClient
    attr_reader :first_calls

    def initialize(host, slow: 0)
      @host = host
      @slow = slow
      @first_calls = 0
    end

    def hosts
      self
    end

    def first
      @first_calls += 1
      sleep(@slow) if @slow.positive?
      @host
    end

    def new(attributes = {})
      FakeHost.new(attributes[:name] || attributes['name'], attributes)
    end
  end

  class ShellAwareNodeClient < FakeNodeClient
    attr_reader :guard_calls, :guard_connections

    def initialize(host, slow: 0)
      super
      @guard_calls = 0
      @guard_connections = []
    end

    def connection(_computer)
      :test_connection
    end

    private

    def with_reusable_shell(connection)
      @guard_calls += 1
      @guard_connections << connection
      yield
    end
  end

  # The resource's own fog client, only as far as this listing touches it:
  # hosts.new is the shape every listed computer arrives in — fog's real
  # Collection#new takes the attributes POSITIONALLY, so the fake does too.
  class FakeCrFog
    def hosts
      self
    end

    def new(attrs = {})
      FakeHost.new(attrs[:name], attrs)
    end

    # The warm switch path: switches.load rebuilds plain readable models from
    # the cached attributes, dialling nothing.
    def switches
      @switches ||= LoadDouble.new
    end

    class LoadDouble
      def load(models)
        models.map { |m| FakeSwitchRead.new(m['name'], m['id']) }
      end
    end
  end

  FakeCluster = Struct.new(:name, :nodes)

  # A block passed to mocha's stubs is NOT reliably executed (the sibling
  # parallel suite records that lesson), so refusals are captured by an
  # ordinary recording object behind Rails.stubs(:logger).
  class RecordingLogger
    attr_reader :warnings

    def initialize
      @warnings = []
    end

    def warn(msg = nil)
      @warnings << msg.to_s
    end

    def method_missing(_name, *_args)
      nil
    end

    def respond_to_missing?(_name, _include_private = false)
      true
    end
  end

  def cr
    @cr ||= begin
      resource = ForemanHyperv::Hyperv.new(name: 'test-cr', url: CR_URL, user: 'u', password: 'p')
      resource.stubs(:client).returns(FakeCrFog.new)
      resource
    end
  end

  def with_memory_cache
    previous = Rails.cache
    Rails.cache = ActiveSupport::Cache::MemoryStore.new
    yield
  ensure
    Rails.cache = previous
  end

  # Foreman's ComputeResourceCache only caches for a persisted resource with
  # caching enabled (cache_enabled? asks both); a form always renders a saved
  # row, so the cache tests stand in one too.
  def caching_cr
    cr.stubs(:persisted?).returns(true)
    cr.stubs(:caching_enabled).returns(true)
    cr
  end

  def test_node_shell_wrapper_uses_the_private_guard_with_the_connection
    client = ShellAwareNodeClient.new(FakeHost.new('node1', {}))

    result = cr.send(:with_node_shell, client) { :ok }

    assert_equal :ok, result
    assert_equal 1, client.guard_calls
    assert_equal [:test_connection], client.guard_connections
  end

  def test_node_shell_wrapper_falls_back_for_clients_without_the_guard
    client = FakeNodeClient.new(FakeHost.new('node1', {}))

    assert_equal :ok, cr.send(:with_node_shell, client) { :ok }
  end

  def test_per_node_reads_route_through_the_per_node_client
    nodes = %w[NODE1 NODE2 NODE3].map { |name| FakeNode.new(name) }
    clients = {}
    nodes.each do |node|
      clients[node.name] = FakeNodeClient.new(FakeHost.new(node.name.downcase, name: node.name.downcase))
      cr.expects(:client_for_node).with(node.name).returns(clients[node.name])
    end

    cr.stubs(:cluster_named).with('cluster-a').returns(FakeCluster.new('cluster-a', nodes))
    hosts = cr.form_computers('cluster-a')

    # The listing names the hosts the per-node clients answered, and fog's
    # heavy Cluster#hosts (node.host through the resource client) was never
    # reached for any of them.
    assert_equal %w[node1 node2 node3], hosts.map(&:name)
    assert_equal({ 'NODE1' => 1, 'NODE2' => 1, 'NODE3' => 1 }, clients.transform_values(&:first_calls))
    assert_equal [0, 0, 0], nodes.map(&:host_calls)
  end

  # The form renders over and over; the node's Get-VMHost report rides the
  # inventory cache between renders. Only a failed or expired read dials again.
  def test_a_second_render_asks_the_nodes_nothing
    with_memory_cache do
      resource = caching_cr
      nodes = %w[NODE1 NODE2].map { |name| FakeNode.new(name) }
      clients = {}
      nodes.each do |node|
        clients[node.name] = FakeNodeClient.new(FakeHost.new(node.name.downcase, name: node.name.downcase))
        resource.stubs(:client_for_node).with(node.name).returns(clients[node.name])
      end

      resource.stubs(:cluster_named).with('cluster-a').returns(FakeCluster.new('cluster-a', nodes))
      first = resource.form_computers('cluster-a')
      second = resource.form_computers('cluster-a')

      assert_equal first.map(&:name), second.map(&:name), 'the cached listing answers the same computers'
      assert_equal({ 'NODE1' => 1, 'NODE2' => 1 }, clients.transform_values(&:first_calls),
                   'the second render rides the cache, not the wire')
    end
  end

  # The fan out is bounded but real: three cold shells overlap instead of
  # queueing behind each other's handshake (the switch-listing pattern).
  def test_cold_node_reads_overlap
    with_memory_cache do
      nodes = %w[NODE1 NODE2 NODE3].map { |name| FakeNode.new(name) }
      nodes.each do |node|
        cr.stubs(:client_for_node).with(node.name).returns(
          FakeNodeClient.new(FakeHost.new(node.name.downcase, name: node.name.downcase), slow: 0.25)
        )
      end

      cr.stubs(:cluster_named).with('cluster-a').returns(FakeCluster.new('cluster-a', nodes))
      took = Benchmark.realtime { cr.form_computers('cluster-a') }

      assert_operator took, :<, 0.6, "three 0.25 s cold reads took #{took.round(2)} s — that is serialized"
    end
  end

  def test_a_node_that_will_not_answer_stays_in_the_listing_name_only
    nodes = [FakeNode.new('NODE1'), FakeNode.new('NODE2')]
    cr.expects(:client_for_node).with('NODE1').returns(FakeNodeClient.new(FakeHost.new('hv-host1', name: 'hv-host1')))
    # A real failure this time — the node client dialed and WinRM did not answer.
    cr.expects(:client_for_node).with('NODE2').at_least_once.raises(
      Fog::Hyperv::Errors::PSError.new(
        Fog::Hyperv::Utils::Winrm::LocalExecOutput.new('', 'WinRM cannot complete the request', 1), 'wsman'
      )
    )

    cr.stubs(:cluster_named).with('cluster-a').returns(FakeCluster.new('cluster-a', nodes))
    hosts = cr.form_computers('cluster-a')

    assert_equal %w[hv-host1 NODE2], hosts.map(&:name)
  end

  # A warm row answers on the request thread with no fan-out at all — the
  # threads exist only for cold shells — and the rebuild is the positional
  # attributes hash fog-core's Collection#new takes, string- or symbol-keyed,
  # never a kwargs splat a real fog collection answers TypeError for.
  def test_a_warm_cache_answers_without_a_thread_and_rebuilds_string_keyed_rows
    with_memory_cache do
      resource = caching_cr
      nodes = %w[NODE1 NODE2].map { |name| FakeNode.new(name) }
      clients = {}
      nodes.each do |node|
        clients[node.name] = FakeNodeClient.new(FakeHost.new(node.name.downcase, name: node.name.downcase))
        resource.stubs(:client_for_node).with(node.name).returns(clients[node.name])
      end
      fingerprint = resource.send(:connection_fingerprint, resource.hyperv_node_overrides)
      nodes.each do |node|
        resource.send(:cache).write(resource.send(:node_hosts_cache_key, node.name, fingerprint),
                                    { 'name' => node.name.downcase, 'version' => '10.0' })
      end

      Thread.stubs(:new).never
      resource.stubs(:cluster_named).with('cluster-a').returns(FakeCluster.new('cluster-a', nodes))
      hosts = resource.form_computers('cluster-a')

      assert_equal %w[node1 node2], hosts.map(&:name)
      assert_equal({ 'NODE1' => 0, 'NODE2' => 0 }, clients.transform_values(&:first_calls),
                   'the warm rows answer without a single Get-VMHost')
    end
  end

  # The switch piggyback: the cold node pass already rides each node's own
  # client, so it fills the switch cache on the way out — the later switch
  # listing finds the answers warm and walks no nodes again.
  def test_the_cold_node_pass_warms_the_switches_so_a_warm_render_walks_no_nodes
    with_memory_cache do
      resource = caching_cr
      nodes = %w[NODE1 NODE2].map { |name| FakeNode.new(name) }
      clients = {}
      hosts_by_node = {}
      nodes.each do |node|
        models = [FakeSwitch.new('name' => 'LAN', 'id' => "guid-#{node.name.downcase}"),
                  FakeSwitch.new('name' => 'SRV-1', 'id' => "guid-#{node.name.downcase}")]
        host = FakeSwitchHost.new(node.name.downcase, { 'name' => node.name.downcase }, models)
        hosts_by_node[node.name] = host
        clients[node.name] = FakeNodeClient.new(host)
        resource.stubs(:client_for_node).with(node.name).returns(clients[node.name])
      end
      resource.stubs(:cluster_named).with('cluster-a').returns(FakeCluster.new('cluster-a', nodes))

      names = resource.available_networks('cluster-a').map(&:name)

      assert_equal %w[LAN SRV-1], names.sort
      assert_equal({ 'NODE1' => 1, 'NODE2' => 1 }, clients.transform_values(&:first_calls),
                   'the node pass ran once per node')
      assert_equal({ 'NODE1' => 1, 'NODE2' => 1 }, hosts_by_node.transform_values(&:switch_calls),
                   'the switch read rode the node pass — one walk, the listing itself')

      again = resource.available_networks('cluster-a').map(&:name)

      assert_equal names.sort, again.sort
      assert_equal({ 'NODE1' => 1, 'NODE2' => 1 }, clients.transform_values(&:first_calls),
                   'the warm render dialled no node again')
      assert_equal({ 'NODE1' => 1, 'NODE2' => 1 }, hosts_by_node.transform_values(&:switch_calls),
                   'and walked no switch read again: the cache answered')
    end
  end

  # A node the resource cannot even address is a dial-time failure, logged
  # once with the refusal, and never retried from a worker: client_for_node
  # is written only by the request thread, which is what keeps the client
  # registry from having a client closed under it.
  def test_a_failing_dial_is_logged_once_and_never_retried_from_a_worker
    nodes = %w[NODE1 NODE2].map { |name| FakeNode.new(name) }
    request_thread = Thread.current
    dial_threads = []
    # Not a Mocha chain: a block on #with is Mocha's ARGUMENT MATCHER (a raising
    # matcher fired inside match? for EVERY invocation and failed the healthy
    # NODE1 dial too), and mocha 2.8 gives #returns/#raises no per-call block.
    # The dial's own behaviour — NODE1 answers, NODE2 refuses and records the
    # dialing thread — is a singleton method on the throwaway instance.
    node1_client = FakeNodeClient.new(FakeHost.new('hv-host1', name: 'hv-host1'))
    cr.define_singleton_method(:client_for_node) do |name|
      if name == 'NODE2'
        dial_threads << Thread.current
        raise Fog::Hyperv::Errors::PSError.new(
          Fog::Hyperv::Utils::Winrm::LocalExecOutput.new('', 'the override host does not resolve', 1), 'wsman'
        )
      else
        node1_client
      end
    end
    recorder = RecordingLogger.new
    Rails.stubs(:logger).returns(recorder)
    warnings = recorder.warnings

    cr.stubs(:cluster_named).with('cluster-a').returns(FakeCluster.new('cluster-a', nodes))
    hosts = cr.form_computers('cluster-a')

    assert_equal %w[hv-host1 NODE2], hosts.map(&:name)
    assert_equal [request_thread], dial_threads.uniq,
                 'the dial that failed ran on the request thread, and nowhere else'
    refusals = warnings.select { |w| w.include?('could not be addressed') }
    assert_equal 1, refusals.size, 'one refusal narrative, not one per worker retry'
    assert_includes refusals.first, 'NODE2'
    assert_includes refusals.first, 'cluster-a'
    assert_includes refusals.first, 'PSError'
  end

  # The node overrides steer WHERE a node is dialed, so an override edit must
  # rotate the node-hosts key or the edit reads the pre-edit node's report.
  def test_a_node_override_edit_rotates_the_node_hosts_key
    plain = cr.send(:connection_fingerprint, cr.hyperv_node_overrides)
    edited = cr.send(:connection_fingerprint, 'node2 = 192.0.2.67:5986')

    refute_equal plain, edited, 'the override text is connection material: its edit rotates the key'
    refute_equal cr.send(:node_hosts_cache_key, 'NODE2', plain),
                 cr.send(:node_hosts_cache_key, 'NODE2', edited)
    assert_match(/\Anode-hosts-node2-/, cr.send(:node_hosts_cache_key, 'NODE2', plain).to_s)
  end

  # The form's entry point: the named cluster gets the resilient listing, no
  # cluster name gets the resource's own listing, and fog's heavy
  # Cluster#hosts — the one that dials every node through the resource client
  # and takes the whole listing down with the first refusal — is not what the
  # form renders.
  def test_form_computers_routes_by_cluster_name
    cluster = FakeCluster.new('cluster-a', [FakeNode.new('NODE1')])
    cr.stubs(:cluster_named).with('cluster-a').returns(cluster)
    cr.expects(:cluster_backed_hosts).with(cluster).returns([FakeHost.new('hv-host1'), FakeHost.new('hv-host2')])
    assert_equal %w[hv-host1 hv-host2], cr.form_computers('cluster-a').map(&:name)

    cr.stubs(:cluster_named).with(nil).returns(nil)
    cr.stubs(:hypervisors).returns([FakeHost.new('hv-host1', nil)])
    assert_equal ['hv-host1'], cr.form_computers(nil).map(&:name)
  end
end
