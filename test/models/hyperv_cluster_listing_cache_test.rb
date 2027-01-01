# frozen_string_literal: true

require 'test_helper'
require 'active_support/test_case'

# The per-cluster reads run once per TTL. The cached path must re-load
# the stored attributes onto a fresh fog collection (load asks the wire for
# nothing), a read that raised must store nothing so the next attempt dials
# again, and a collection that cannot re-load passes through rather than
# lying about being cached.
ENV['RAILS_ENV'] = 'test'
unless defined?(FOREMAN_BOOT)
  FOREMAN_BOOT = [
    File.expand_path('../../config/environment.rb', __dir__),
    File.expand_path('../../../config/environment.rb', __dir__),
    File.expand_path('../../../../config/environment.rb', __dir__)
  ].find { |path| File.exist?(path) }
end
require FOREMAN_BOOT if FOREMAN_BOOT && !(defined?(Rails) && Rails.application)

class HypervClusterListingCacheTest < ActiveSupport::TestCase
  alias assert_not refute

  def setup
    unless FOREMAN_BOOT || (defined?(Rails) && Rails.application)
      skip 'Needs a booted Foreman (rake test:plugins): these cover model-level cache semantics.'
    end
    begin
      require 'mocha/minitest'
    rescue LoadError
      skip 'mocha is not available outside the Foreman test bundle.'
    end
  end

  Item = Struct.new(:name, :attributes)

  # The fog collection shape: all() dials and answers models, load() puts
  # attribute hashes on a fresh instance without dialing.
  class Collection
    attr_reader :all_calls

    def initialize(names, raise_error: nil, loaded: nil)
      @names = names
      @raise_error = raise_error
      @items = loaded
    end

    def all
      @all_calls = (@all_calls || 0) + 1
      raise @raise_error if @raise_error

      @names.map { |n| Item.new(n, { name: n }) }
    end

    def load(attrs)
      Collection.new(@names, loaded: attrs.map { |a| Item.new(a[:name], a) })
    end

    def first
      @items&.first
    end

    def map(&blk)
      @items.map(&blk)
    end

    # The loaded collection answers Array() the way a fog collection does.
    def each(&blk)
      @items.each(&blk)
    end

    def to_a
      @items.dup
    end
  end

  # The cluster double: fog's own nodes/shared_volumes getters dial eagerly
  # (the defect the cache rules contain), so the double's getters dial
  # through the collection — the count the tests make — and the service's
  # collections hydrate the cached rows.
  class FakeCluster
    attr_reader :name, :service

    def initialize(nodes: nil, volumes: nil, name: 'HV-C1')
      @name = name
      @nodes = nodes
      @volumes = volumes || nodes
      @service = FakeService.new(@nodes, @volumes)
    end

    def nodes
      @nodes.all
    end

    def shared_volumes
      @volumes.all
    end

    class FakeService
      attr_reader :cluster_nodes, :cluster_shared_volumes

      def initialize(nodes, volumes)
        @cluster_nodes = nodes
        @cluster_shared_volumes = volumes
      end
    end
  end

  # The minimal ComputeResourceCache contract the plugin leans on: store on
  # success, hand back what was stored, drop on delete.
  class FakeCache
    def initialize
      @store = {}
    end

    def cache(key)
      return @store[key] if @store.key?(key)

      value = yield
      @store[key] = value
      value
    end

    delegate :delete, to: :@store
  end

  def build_cr
    cr = ForemanHyperv::Hyperv.new(name: 'test-cr', url: 'http://hv.example:5985/wsman', user: 'u', password: 'p')
    cr.stubs(:cache).returns(FakeCache.new)
    # The cache keys are scoped by the endpoint's cluster verdict; the key's
    # scope is not what these tests assert, and an unstubbed probe would dial.
    cr.stubs(:cluster_endpoint?).returns(false)
    cr
  end

  # One stub per test: a fresh stub('cluster') per call would leave the
  # stubbed nodes() on an object the code never sees.
  def cluster
    @cluster ||= stub('cluster', name: 'HV-C1')
  end

  def test_the_node_listing_dials_once_across_reads
    cr = build_cr
    collection = Collection.new(%w[NODE1 NODE2])
    cluster = FakeCluster.new(nodes: collection)

    first = cr.send(:cached_cluster_nodes, cluster)

    assert_equal 1, collection.all_calls, 'the cold miss dials once'
    assert_equal %w[NODE1 NODE2], first.map(&:name)

    second = cr.send(:cached_cluster_nodes, cluster)

    assert_equal %w[NODE1 NODE2], second.map(&:name)
    assert_equal 1, collection.all_calls, 'the warm hit makes zero WinRM calls'
  end

  def test_a_dropping_invalidate_makes_the_next_read_dial_again
    cr = build_cr
    collection = Collection.new(%w[NODE1])
    cluster = FakeCluster.new(nodes: collection)

    cr.send(:cached_cluster_nodes, cluster)
    cr.send(:invalidate_hyperv_cache, cr.send(:cluster_nodes_cache_key, cluster))
    cr.send(:cached_cluster_nodes, cluster)

    assert_equal 2, collection.all_calls, 'the dropped answer is re-read, not resuscitated'
  end

  def test_a_read_that_raised_stored_nothing
    cr = build_cr
    collection = Collection.new([], raise_error: SocketError.new('node down'))
    cluster = FakeCluster.new(nodes: collection)

    assert_raises(SocketError) { cr.send(:cached_cluster_nodes, cluster) }
    assert_raises(SocketError) { cr.send(:cached_cluster_nodes, cluster) }

    assert_equal 2, collection.all_calls, 'an outage is not cached as an answer'
  end

  def test_a_collection_that_cannot_re_load_passes_through_uncached
    cr = build_cr
    plain = [%w[NODE1], %w[NODE2]]
    cluster = stub('cluster', name: 'HV-C1', service: stub('service', cluster_nodes: Object.new))
    cluster.stubs(:nodes).returns(plain)

    assert_same plain, cr.send(:cached_cluster_nodes, cluster),
                'no load, no caching — the raw collection answers untouched'
  end

  def test_the_shared_volumes_follow_the_same_rule
    cr = build_cr
    collection = Collection.new(['C:\\ClusterVolume'])
    cluster = FakeCluster.new(volumes: collection)

    cr.send(:cached_shared_volumes, cluster)
    cr.send(:cached_shared_volumes, cluster)

    assert_equal 1, collection.all_calls
  end

  # Every key rides the connection fingerprint — and the listings also ride
  # the node overrides: a connection edit must not be served the previous
  # connection's answers. The listing that decides the page's shape, the
  # verdict, the switches and the scope-based listings are all included; the
  # doctrine is connection_fingerprint's own ("any connection edit ... reads
  # live").
  def test_a_connection_edit_misses_every_cached_answer
    cr = build_cr
    host = stub('host', name: 'NODE1')
    keys = lambda do
      [
        cr.send(:clusters_cache_key),
        cr.send(:cluster_verdict_cache_key),
        cr.send(:hypervisors_cache_key),
        cr.send(:cluster_nodes_cache_key, cluster),
        cr.send(:shared_volumes_cache_key, cluster),
        cr.send(:node_addresses_cache_key),
        cr.send(:switches_cache_key, host)
      ]
    end

    before = keys.call
    before.each { |key| cr.send(:cache).cache(key) { 'stale' } }

    cr.url = 'http://hv2.example:5985/wsman'
    cr.user = 'u2'
    cr.password = 'p2'
    cr.hyperv_node_overrides = 'NODE1 = 192.0.2.5'

    after = keys.call
    assert_empty before & after, 'no pre-edit key survives a connection edit'
    after.each do |key|
      assert_equal 'fresh', cr.send(:cache).cache(key) { 'fresh' },
                   "the pre-edit entry must not answer the edited key #{key}"
    end
  end

  # The index page asks endpoint_cluster once per clustered row. Under a
  # listing that cannot be read, the memoised answer serves every row: the
  # flap pair runs once for the page, not once per row.
  def test_an_unreadable_listing_costs_one_flap_pair_across_the_whole_page
    cr = build_cr
    cr.stubs(:cluster_endpoint?).returns(true)
    cr.stubs(:flap_pause)
    collection = Collection.new([], raise_error: SocketError.new('listing down'))
    cr.stubs(:client).returns(stub('client', clusters: collection))

    5.times { assert_nil cr.endpoint_cluster }

    assert_equal 2, collection.all_calls, 'one flap pair for the page — not one per clustered row'
  end

  # The Edit Host form renders right after the inventory read populated the
  # node list: the cached list answers the names, and a second render (or a
  # preferred-owners save) must not re-dial Get-ClusterNode.
  def test_the_node_names_ride_the_cached_node_list
    cr = build_cr
    cr.stubs(:cluster_endpoint?).returns(true)
    cr.stubs(:hyperv_cache_scope).returns('hv-c1') # the cluster name in the key would be read live
    collection = Collection.new(%w[NODE1 NODE2])
    cluster = FakeCluster.new(nodes: collection)
    cr.stubs(:endpoint_cluster).returns(cluster)

    assert_equal %w[NODE1 NODE2], cr.send(:cluster_node_names)
    assert_equal %w[NODE1 NODE2], cr.send(:cluster_node_names)

    assert_equal 1, collection.all_calls, 'the cached node list answered both renders'
  end

  # When a clustered endpoint could not list its cluster, the names still come
  # from the endpoint's own node list — the live read the cached path replaced.
  def test_the_node_names_still_read_live_without_an_endpoint_cluster
    cr = build_cr
    cr.stubs(:cluster_endpoint?).returns(true)
    node_rows = [Struct.new(:name).new('NODE1'), Struct.new(:name).new('NODE2')]
    cr.stubs(:endpoint_cluster).returns(nil)
    cr.stubs(:client).returns(stub('client', cluster_nodes: node_rows))

    assert_equal %w[NODE1 NODE2], cr.send(:cluster_node_names)
  end

  def test_a_stand_alone_host_has_no_node_names_and_asks_for_none
    cr = build_cr
    cr.expects(:client).never

    assert_nil cr.send(:cluster_node_names)
  end

  # Membership belongs to the endpoint, not to one request: inside the TTL a
  # probed verdict is the answer, so a stand-alone page pays no speculative
  # cluster hop and a clustered page no cold probe. A miss keeps the
  # established flap re-ask, and only an ANSWERED verdict is ever stored.
  class ProbeCounter
    attr_reader :calls

    def initialize(answer)
      @answer = answer
      @calls = 0
    end

    def supports_clusters?
      @calls += 1
      @answer
    end
  end

  # The gate is private; the direct asks in the flap suite reach it the same way.
  def cr_endpoint(resource)
    resource.send(:cluster_endpoint?)
  end

  # unscoped: core's default scope is taxonomy-scoped, and these fresh rows
  # belong to no taxonomy.
  def test_the_probed_cluster_verdict_is_answered_from_cache_on_the_next_request
    Rails.cache.clear
    # Authorizable answers create! with a permission error for a user who
    # cannot create compute resources; the anonymous admin can.
    previous_user = User.current
    User.current = User.anonymous_admin
    ForemanHyperv::Hyperv.any_instance.stubs(:flap_pause)
    attrs = { name: 'verdict-cr', url: 'http://hv.example:5985/wsman', user: 'u', password: 'p' }

    first = ForemanHyperv::Hyperv.create!(attrs)
    yes = ProbeCounter.new(true)
    first.stubs(:client).returns(yes)
    assert cr_endpoint(first)
    assert_equal 1, yes.calls

    second = ForemanHyperv::Hyperv.unscoped.find_by(id: first.id)
    second.stubs(:client).returns(yes)
    assert cr_endpoint(second), 'the stored verdict answers the next request'
    assert_equal 1, yes.calls, 'the cached verdict must not re-probe'

    other = ForemanHyperv::Hyperv.create!(attrs.merge(name: 'verdict-cr-2'))
    no = ProbeCounter.new(false)
    other.stubs(:client).returns(no)
    assert_not cr_endpoint(other)
    assert_equal 1, no.calls, 'a confirmed no is the verdict at once — the gate re-probes nothing'

    saved = ForemanHyperv::Hyperv.unscoped.find_by(id: other.id)
    saved.stubs(:client).returns(no)
    assert_not cr_endpoint(saved), 'a stand-alone verdict is stored too — that is the fast path'
    assert_equal 1, no.calls
  ensure
    User.current = previous_user if defined?(previous_user)
    Rails.cache.clear
  end
end
