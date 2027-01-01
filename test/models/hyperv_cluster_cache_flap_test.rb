# frozen_string_literal: true

require 'test_helper'

# One probe flap must not poison the cluster cache.
#
# The cluster-membership probe is tri-state: a confident true/false is the
# host's answer, while a nil means a transport flap or other indeterminate
# read. A flap used to fold into false, memoize the stand-alone answer for
# the whole instance, and write [] under the clusters key at core's 180-minute
# default; placement, storage attribution, and the bootdisk CSV roots all read
# that listing, so one flap refused them for hours.
#
# The fix removes the stand-alone re-probe sleep from the gate: fog's client
# memo already owns the confident answers (true and permanent refusal), so a
# nil is a could-not-answer — it caches nothing, reports false for this
# request, marks the failed read so the listing answers nil, and the next
# request re-asks. No 2-second flap pause sits on the critical path. The
# listing read keeps its own retry (a raise answers nil, which keeps a fold
# out of the cache); what may still cache is a real listing, an honest empty,
# and the [] of a CONFIRMED stand-alone verdict. A gate memo that came from a
# RAISE keeps the established fold but is no verdict: it answers the
# failed-read nil and caches nothing either.
class HypervClusterCacheFlapTest < ActiveSupport::TestCase
  CR_URL = 'http://node1.lab.example:5985/wsman'

  # A cluster as fog reports it: only the attributes hop matters here. NODES
  # rides as a plain array so the node listing passes through uncached and
  # the tests watch only the answer the hypervisor listing writes.
  ClusterDouble = Struct.new(:name, :nodes) do
    def attributes
      { name: name }
    end
  end

  # A fog whose cluster probe answers from a scripted list (the last answer
  # repeats). A flap IS this shape from the plugin's seat: the tri-state fog
  # probe answers nil when the link refuses, so only the SEQUENCE tells a
  # hiccup from a stand-alone host — a flap's next ask says yes, a
  # stand-alone host answers false every time. The clusters listing counts
  # its asks and raises a scripted number of times before answering.
  class FlapFog
    attr_reader :probe_calls, :listing_calls, :host_calls, :address_calls

    def initialize(probe_answers:, clusters: [], raise_times: 0, probe_raise_times: 0,
                   hosts: [], raise_host_times: 0, address_answer: nil)
      @probe_answers = probe_answers
      @clusters = clusters
      @raise_times = raise_times
      @probe_raise_times = probe_raise_times
      @probe_calls = 0
      @listing_calls = 0
      @host_calls = 0
      @address_calls = 0
      @hosts = hosts
      @raise_host_times = raise_host_times
      @address_answer = address_answer
      @collection = Listing.new(self)
      @hosts_listing = HostsListing.new(self)
    end

    def supports_clusters?
      @probe_calls += 1
      raise Timeout::Error, 'fog outside its swallow-everything contract' if @probe_calls <= @probe_raise_times

      @probe_answers[[@probe_calls - 1, @probe_answers.size - 1].min]
    end

    def clusters
      @collection
    end

    # The stand-alone host listing: counted like the cluster one, so "the
    # listing ran twice" is a claim over the fog surface.
    def hosts
      @hosts_listing
    end

    def next_host_listing
      @host_calls += 1
      raise Timeout::Error, 'simulated WinRM flap' if @host_calls <= @raise_host_times

      @hosts
    end

    # The cluster address read, counted: two asks of this script is two cold
    # shells on the wire.
    def cluster_nodes
      []
    end

    def run_cmd(_script, _skip_json: nil)
      @address_calls += 1
      raise Timeout::Error, 'simulated WinRM flap' if @address_answer.nil?

      Struct.new(:stdout).new(@address_answer)
    end

    def next_listing
      @listing_calls += 1
      raise Timeout::Error, 'simulated WinRM flap' if @listing_calls <= @raise_times

      @clusters
    end

    # The fog collection: #all is the live read, #load the attribute side
    # core's collection takes back to the page — the fake hands the array
    # straight back so tests see exactly what was (or was not) cached.
    class Listing
      def initialize(fog)
        @fog = fog
      end

      def all
        @fog.next_listing
      end

      # Fog's #load hands back MODELS built from the attribute hashes; the
      # fake rebuilds ClusterDoubles carrying the scripted node array, so
      # endpoint_cluster receives exactly what the wire would give it.
      def load(list)
        list.map do |attrs|
          ClusterDouble.new(attrs[:name], @fog.scripted_nodes(attrs[:name]))
        end
      end
    end

    # The same shape for the hypervisor listing available_hypervisors reads:
    # #load rebuilds host models, exactly what the page and the tests consume.
    class HostsListing
      def initialize(fog)
        @fog = fog
      end

      def all
        @fog.next_host_listing
      end

      def load(list)
        list.map { |attrs| HostDouble.new(attrs[:name] || attrs['name']) }
      end

      def new(name:, **_rest)
        HostDouble.new(name)
      end
    end

    def scripted_nodes(name)
      @clusters.detect { |cluster| cluster.name == name }&.nodes
    end
  end

  # A host, a cluster node, and the per-node client the listing fans out to.
  # Nodes answer a plain array, so the node listing itself passes through
  # uncached and these tests watch only the answer they write.
  HostDouble = Struct.new(:name) do
    def attributes
      { name: name }
    end
  end
  NodeDouble = Struct.new(:name)

  class NodeHosts
    attr_reader :first_calls

    def initialize(name)
      @name = name
      @first_calls = 0
    end

    def first
      @first_calls += 1
      HostDouble.new(@name)
    end

    def new(attributes)
      HostDouble.new(attributes[:name] || attributes['name'])
    end
  end

  class NodeClientDouble
    attr_reader :hosts

    def initialize(name)
      @hosts = NodeHosts.new(name)
    end
  end

  # A fog that does not carry the cluster vocabulary at all: it cannot flap,
  # it cannot be re-asked, and it must not be dialed.
  SilentFog = Class.new

  def build_cr(fog)
    cr = ForemanHyperv::Hyperv.new(name: 'test-cr', url: CR_URL, user: 'u', password: 'p')
    cr.stubs(:client).returns(fog)
    # The listing-read retry still waits out the flap pause; the suite pins
    # the CALLS and never runs the clock. The membership gate no longer uses
    # it at all.
    cr.stubs(:flap_pause)
    cr
  end

  # Core's cache is only live for a persisted, CACHING-ENABLED resource
  # (ComputeResourceCache#cache_enabled? asks both). These tests ride the
  # REAL ComputeResourceCache and the real Rails cache store under an id no
  # other test uses; keys are deleted before and after so the shared store
  # keeps no residue.
  def build_persisted_cr(fog, id: 987_654)
    cr = build_cr(fog)
    cr.stubs(:persisted?).returns(true)
    cr.stubs(:id).returns(id)
    cr.stubs(:caching_enabled).returns(true)
    cr
  end

  def clusters_key(cr)
    "#{cr.send(:cache).send(:cache_key)}#{cr.send(:clusters_cache_key)}"
  end

  def cleanup_cache(cr)
    cache_key = cr.send(:cache).send(:cache_key)
    fp = cr.send(:connection_fingerprint, cr.hyperv_node_overrides)
    Rails.cache.delete(clusters_key(cr))
    Rails.cache.delete("#{cache_key}standalone-#{fp}-hypervisors")
    Rails.cache.delete("#{cache_key}cluster-a-#{fp}-hypervisors")
    Rails.cache.delete("#{cache_key}standalone-#{fp}-node-addresses")
    Rails.cache.delete("#{cache_key}cluster-a-#{fp}-node-addresses")
    Rails.cache.delete("#{cr.send(:cluster_verdict_cache).send(:cache_key)}#{cr.send(:cluster_verdict_cache_key)}")
    Rails.cache.delete("compute_resource_#{cr.id}-cache_scope_key")
  end

  # Rails.cache.write is watched on the store's singleton — the only seat
  # from which the duration an entry is WRITTEN with is observable. The
  # original bound Method is captured and re-bound in ensure: a singleton
  # entry remains, but it points at the store's own original write, so the
  # store answers write exactly as before. The body touches only closure
  # locals (an ivar here would bind to the CACHE STORE, not the test).
  def watch_writes
    writes = []
    original = Rails.cache.method(:write)
    Rails.cache.define_singleton_method(:write) do |key, value, options = nil, &blk|
      opts = options || {}
      writes << [key.to_s, value, opts[:expires_in]]
      original.call(key, value, options, &blk)
    end
    begin
      yield writes
      writes
    ensure
      Rails.cache.define_singleton_method(:write, original)
    end
  end

  def cluster_writes(writes)
    writes.select { |(key, _value, _ttl)| key.include?('clusters') }
  end

  # ---- the gate: a nil is indeterminate, a confident answer ends the question

  def test_one_flapped_nil_is_reported_false_and_never_becomes_a_cached_verdict
    fog = FlapFog.new(probe_answers: [nil])
    cr = build_cr(fog)
    cr.expects(:flap_pause).never

    assert_equal false, cr.send(:cluster_endpoint?),
                 'a nil is a could-not-answer reported false for this request, not a verdict'
    assert_equal 1, fog.probe_calls, 'no re-probe sleep, no second ask on this request'
    assert_equal true, cr.instance_variable_get(:@cluster_probe_raised),
                 'the nil marks the failed read so the listing never folds to a verdict'
  end

  def test_a_flapped_nil_caches_nothing_and_the_next_request_re_asks
    fog = FlapFog.new(probe_answers: [nil, true], clusters: [ClusterDouble.new('mock-cluster')])
    cr = build_persisted_cr(fog)
    cleanup_cache(cr)

    begin
      first = nil
      writes = watch_writes { first = cr.send(:cluster_endpoint?) }

      assert_equal false, first
      assert_empty cluster_writes(writes), 'a nil is never stored — an unreadable endpoint is no verdict'

      # A fresh instance (the next request) reads past the stale nothing and
      # learns the truth from the cleared link.
      fresh = build_persisted_cr(fog)
      assert_equal true, fresh.send(:cluster_endpoint?),
                   'the nil left nothing behind: the next request reads the truth'
    ensure
      cleanup_cache(cr)
    end
  end

  def test_a_confirmed_no_is_the_verdict_with_no_sleep_and_no_re_ask
    fog = FlapFog.new(probe_answers: [false])
    cr = build_cr(fog)
    cr.expects(:flap_pause).never

    assert_equal false, cr.send(:cluster_endpoint?)
    assert_equal 1, fog.probe_calls, 'the confident no is accepted at once — the stand-alone path pays no pause'
  end

  def test_a_yes_pays_the_gate_nothing
    fog = FlapFog.new(probe_answers: [true])
    cr = build_cr(fog)
    cr.expects(:flap_pause).never

    assert_equal true, cr.send(:cluster_endpoint?)
    assert_equal 1, fog.probe_calls, 'a yes is accepted at once — no re-ask, no pause'
  end

  def test_a_fog_without_the_vocabulary_is_answered_false_without_a_pause
    cr = build_cr(SilentFog.new)
    cr.expects(:flap_pause).never

    assert_equal false, cr.send(:cluster_endpoint?),
                 'a fog that cannot answer this question cannot flap — no dial, no re-ask'
  end

  def test_a_nil_then_yes_endpoint_builds_the_cluster_lifetime_and_lists_on_the_re_ask
    # The flapped request reports false; the link clears and a fresh request
    # re-asks, learns yes, and gets the cluster lifetime and the listing.
    fog = FlapFog.new(probe_answers: [nil, true], clusters: [ClusterDouble.new('mock-cluster')])

    flapped = build_cr(fog)
    assert_equal false, flapped.send(:cluster_endpoint?), 'the nil reports false for its own request'

    cleared = build_cr(fog)
    listed = cleared.clusters

    cache = cleared.send(:cache)
    assert_equal 5.minutes, cache.entry_duration,
                 'the cleared-link yes must not give its entries core 180.minutes'
    assert_equal 180.minutes, cache.cache_duration,
                 'and the shared cache scope keeps the lifetime core gives it, young entries notwithstanding'
    assert_equal ['mock-cluster'], listed.pluck(:name),
                 'the cluster the re-ask confirmed keeps its listing'
  end

  # ---- the listing: failed reads answer empty but never reach the cache

  def test_a_failed_listing_answers_nil_not_the_empty_verdict
    fog = FlapFog.new(probe_answers: [true], clusters: [], raise_times: 5)
    cr = build_cr(fog)
    cr.expects(:flap_pause).once

    assert_nil cr.send(:_clusters),
               'nil is "the read failed" — the answer that keeps it out of the cache; [] is a VERDICT'
    assert_equal 2, fog.listing_calls, 'the listing rides the contract read-retry: one pause, one re-read'
  end

  # Cold miss + transport down: base's fold cached its [] (truthy in Ruby —
  # core's cache then SERVES it for the whole TTL); the branch writes nothing
  # and the next request reads the truth.
  def test_a_failed_listing_answers_empty_writes_nothing_and_the_next_request_recovers
    # raise_times 2: every read of the FIRST call (two attempts across the
    # pause) fails; the transport is back for the request after it.
    fog = FlapFog.new(probe_answers: [true], clusters: [ClusterDouble.new('mock-cluster')],
                      raise_times: 2)
    cr = build_persisted_cr(fog)
    cleanup_cache(cr)

    begin
      listed = nil
      writes = watch_writes { listed = cr.clusters }

      assert_equal [], listed, 'the page gets the same degraded empty it gets today'
      assert_empty cluster_writes(writes),
                   'the failed read writes NOTHING (base wrote its fold [] under the key)'

      assert_equal [], cr.clusters, 'the same page does not ask again'
      assert_equal 2, fog.listing_calls

      recovered = build_persisted_cr(fog).clusters
      assert_equal ['mock-cluster'], recovered.pluck(:name),
                   'the failed read left nothing behind: the next request reads the truth, ' \
                   'where base served its cached [] for the whole TTL'
    ensure
      cleanup_cache(cr)
    end
  end

  def test_a_single_flap_of_the_listing_itself_is_absorbed_by_the_retry
    fog = FlapFog.new(probe_answers: [true], clusters: [ClusterDouble.new('mock-cluster')],
                      raise_times: 1)
    cr = build_persisted_cr(fog)
    cr.expects(:flap_pause).once
    cleanup_cache(cr)

    begin
      listed = nil
      writes = watch_writes { listed = cr.clusters }

      assert_equal 2, fog.listing_calls, 'the first raise is retried once across the pause'
      assert_equal ['mock-cluster'], listed.pluck(:name), 'the retry answers the page the truth'
      cached = cluster_writes(writes)
      assert_equal 1, cached.size, 'the READ that succeeded is the answer that caches'
      assert_equal 5.minutes, cached.first[2], 'at the cluster lifetime the confirmed gate picked'
    ensure
      cleanup_cache(cr)
    end
  end

  # ---- what may still cache: verdicts and honest answers

  def test_a_confirmed_standalone_verdict_still_caches_the_empty
    fog = FlapFog.new(probe_answers: [false])
    cr = build_persisted_cr(fog)
    cr.expects(:flap_pause).never
    cleanup_cache(cr)

    begin
      listed = nil
      writes = watch_writes { listed = cr.clusters }

      assert_equal [], listed
      assert_equal 1, fog.probe_calls, 'the confident no is accepted at once — no pause, no re-ask'
      cached = cluster_writes(writes)
      assert_equal 1, cached.size,
                   'the tri-state fix must not become a no-caching-ever: a CONFIRMED verdict caches'
      assert_equal [], cached.first[1]
      assert_equal 180.minutes, cached.first[2], 'a stand-alone endpoint keeps core 180.minutes'
    ensure
      cleanup_cache(cr)
    end
  end

  def test_an_honest_empty_listing_caches_at_the_cluster_lifetime
    fog = FlapFog.new(probe_answers: [true], clusters: [])
    cr = build_persisted_cr(fog)
    cleanup_cache(cr)

    begin
      writes = watch_writes { cr.clusters }

      cached = cluster_writes(writes)
      assert_equal 1, cached.size, 'an endpoint that truly lists nothing writes its honest empty'
      assert_equal [], cached.first[1]
      assert_equal 5.minutes, cached.first[2],
                   'on a clustered endpoint even the empty lives five minutes, not three hours'
    ensure
      cleanup_cache(cr)
    end
  end

  def test_the_listing_gate_rides_the_confirmed_answer_and_probes_nothing_fresh
    fog = FlapFog.new(probe_answers: [true], clusters: [ClusterDouble.new('mock-cluster')])
    cr = build_persisted_cr(fog)
    cleanup_cache(cr)

    begin
      watch_writes { cr.clusters }

      assert_equal 1, fog.probe_calls,
                   'one confirmed answer serves the lifetime AND the listing gate; base asked ' \
                   'twice on a cold miss, and those two asks could disagree mid-flap'
    ensure
      cleanup_cache(cr)
    end
  end

  # ---- the raise door: fog outside its own contract ----

  def test_a_gate_memo_from_a_raising_probe_folds_but_caches_nothing
    # supports_clusters? RAISING is fog outside its tri-state contract. The
    # gate keeps the established fold (the warn, the false memo, no re-ask —
    # a raise short-circuits the gate), but the fold is a could-not-answer,
    # not a verdict: the listing answers the failed-read nil, so the store
    # gets neither the fold's [] nor a stand-alone 180.minutes over it. Base
    # cached [] here for three hours — the same poison through the raise door.
    fog = FlapFog.new(probe_answers: [], probe_raise_times: 10)
    cr = build_persisted_cr(fog)
    cr.expects(:flap_pause).never
    cleanup_cache(cr)

    begin
      listed = nil
      writes = watch_writes { listed = cr.clusters }

      assert_equal [], listed, 'the page still gets the degraded empty it gets today'
      assert_equal false, cr.send(:cluster_endpoint?), 'the established fold: the false memo stands'
      assert_equal 1, fog.probe_calls, 'the raise short-circuits the gate'
      assert_empty cluster_writes(writes),
                   'a raise-fold caches NOTHING (base wrote its [] at 180.minutes here)'
    ensure
      cleanup_cache(cr)
    end
  end

  # ---- the listing scope: an indeterminate verdict reads live, caches nothing

  # The listings' shape rides in the keys, so a flapped probe must not pin
  # them under either shape: each call runs its own live read and writes
  # nothing. Base folded the nil to stand-alone, keyed the listing under
  # 'standalone', and served that for the whole TTL.
  def test_a_flapped_probe_runs_each_hypervisor_listing_live_and_writes_no_key
    fog = FlapFog.new(probe_answers: [nil], hosts: [HostDouble.new('hv-host1')])
    cr = build_persisted_cr(fog)
    cleanup_cache(cr)

    begin
      listed = nil
      writes = watch_writes { listed = cr.available_hypervisors }
      assert_equal ['hv-host1'], listed.map(&:name)

      listed = nil
      writes += watch_writes { listed = cr.available_hypervisors }

      assert_equal 2, fog.host_calls,
                   'the indeterminate scope writes nothing, so NOTHING can answer the next call: ' \
                   'both calls dialed their own listing'
      assert_empty writes.select { |(key, _v, _t)| key.end_with?('-hypervisors') },
                   'an indeterminate verdict caches no listing under any shape'
    ensure
      cleanup_cache(cr)
    end
  end

  def discover(cr)
    cr.node_routing.resolve('node1', order: %i[discovery])
  end

  # The address read follows the same rule: a flapped probe sends the script
  # on every request, while a confirmed verdict caches the answer once. A
  # stale shape here is a placement dial to a retired address.
  def test_a_flapped_probe_sends_the_address_script_every_request_a_confirmed_verdict_once
    answer = Fog::JSON.encode(
      'clusterName' => 'mock-cluster',
      'interfaces' => [{ 'node' => 'node1', 'adapter' => 'node1 - External',
                         'network' => 'Cluster Network 1', 'address' => '192.0.2.66', 'netRole' => 3 }]
    )

    flapped_fog = FlapFog.new(probe_answers: [nil])
    first_cr = build_persisted_cr(flapped_fog)
    second_cr = build_persisted_cr(flapped_fog)
    cleanup_cache(first_cr)

    begin
      writes = []
      writes += watch_writes { assert_raises(ForemanHyperv::OperationRefused) { discover(first_cr) } }
      writes += watch_writes { assert_raises(ForemanHyperv::OperationRefused) { discover(second_cr) } }

      assert_equal 2, flapped_fog.address_calls,
                   'the indeterminate scope caches no answer: each request re-dials the address read'
      assert_empty(writes.select { |(key, _v, _t)| key.end_with?('-node-addresses') })
    ensure
      cleanup_cache(first_cr)
    end

    settled_fog = FlapFog.new(probe_answers: [false], address_answer: answer)
    warm_first = build_persisted_cr(settled_fog)
    warm_second = build_persisted_cr(settled_fog)
    cleanup_cache(warm_first)

    begin
      watch_writes { discover(warm_first) }
      watch_writes { discover(warm_second) }

      assert_equal 1, settled_fog.address_calls,
                   'the confirmed stand-alone scope owns the key: the second request rides the answer'
    ensure
      cleanup_cache(warm_first)
    end
  end

  def test_a_confirmed_standalone_verdict_writes_the_standalone_hypervisors_key
    fog = FlapFog.new(probe_answers: [false], hosts: [HostDouble.new('hv-host1')])
    cr = build_persisted_cr(fog)
    cleanup_cache(cr)

    begin
      listed = nil
      writes = watch_writes { listed = cr.available_hypervisors }

      assert_equal ['hv-host1'], listed.map(&:name)
      scoped = writes.select { |(key, _v, _t)| key.end_with?('-hypervisors') }
      assert_equal 1, scoped.size
      assert_includes scoped.first[0], 'standalone-',
                      'the scope names the verdict; the fingerprint rides between scope and suffix'

      cr.available_hypervisors
      assert_equal 1, fog.host_calls, 'the confirmed shape owns the key: the second render rides it'
    ensure
      cleanup_cache(cr)
    end
  end

  def test_a_confirmed_cluster_writes_its_own_scoped_hypervisors_key
    nodes = [NodeDouble.new('NODE2')]
    fog = FlapFog.new(probe_answers: [true], clusters: [ClusterDouble.new('cluster-a', nodes)])
    cr = build_persisted_cr(fog)
    cr.stubs(:client_for_node).returns(NodeClientDouble.new('node2'))
    cleanup_cache(cr)

    begin
      listed = nil
      writes = []
      begin
        writes += watch_writes { listed = cr.available_hypervisors }
      ensure
        writes.each { |(key, _v, _t)| Rails.cache.delete(key) }
      end

      assert_equal ['node2'], listed.map(&:name),
                   'the cluster listing answered its node through the node client'
      scoped = writes.select { |(key, _v, _t)| key.end_with?('-hypervisors') }
      assert_equal 1, scoped.size
      assert_includes scoped.first[0], 'cluster-a',
                      'the cluster name is the shape: a node-listing resource never answers its ' \
                      'old stand-alone entry'
      refute(scoped.any? { |(key, _v, _t)| key.include?('standalone-hypervisors') })
    ensure
      cleanup_cache(cr)
    end
  end

  # The W4 poisoning case: the verdict CONFIRMS cluster, but the listing read
  # fails. Base composed endpoint_cluster through the raw supports_clusters?
  # dial, fell to the stand-alone host list, and wrote THAT under the
  # cluster-scoped key — one stand-alone host poisoning every later render.
  # The raise is the verdict: empty to the page, nothing to the store.
  def test_a_confirmed_cluster_whose_listing_fails_answers_empty_and_writes_no_hypervisors_key
    fog = FlapFog.new(probe_answers: [true], clusters: [], raise_times: 5)
    cr = build_persisted_cr(fog)
    cleanup_cache(cr)

    begin
      listed = nil
      writes = watch_writes { listed = cr.available_hypervisors }

      assert_equal [], listed, 'the failed cluster listing degrades to the empty page, not a guess'
      assert_equal 0, fog.host_calls,
                   'the stand-alone host list is NEVER read behind a confirmed cluster verdict'
      assert_empty writes.select { |(key, _v, _t)| key.end_with?('-hypervisors') },
                   'nothing writable: no stand-alone answer may enter under the cluster shape'
    ensure
      cleanup_cache(cr)
    end
  end
end
