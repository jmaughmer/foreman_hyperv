# frozen_string_literal: true

require 'test_helper'

# Public listing coverage for the verdict cache: a warm request reuses the
# membership answer without turning the machine listing itself into a cache.
class HypervListingCachePipelineTest < ActiveSupport::TestCase
  Vm = Struct.new(:id, :name, keyword_init: true) do
    def attributes
      { id: id, name: name }
    end
  end

  Node = Struct.new(:name)

  class Servers
    attr_reader :calls

    def initialize(rows)
      @rows = rows
      @calls = 0
    end

    def all(_filters = {})
      @calls += 1
      @rows
    end

    def load(_attributes)
      @rows
    end
  end

  class Nodes
    attr_reader :calls

    def initialize(names = [], error: nil)
      @names = names
      @error = error
      @calls = 0
    end

    def all
      @calls += 1
      raise @error if @error

      @names.map { |name| Node.new(name) }
    end
  end

  class Fog
    attr_reader :probe_calls, :servers_collection, :nodes_collection

    def initialize(rows, node_names: [], nodes_error: nil)
      @servers_collection = Servers.new(rows)
      @nodes_collection = Nodes.new(node_names, error: nodes_error)
      @probe_calls = 0
    end

    def supports_clusters?
      @probe_calls += 1
      true
    end

    def servers
      @servers_collection
    end

    def cluster_nodes
      @nodes_collection
    end

    def close; end
  end

  class VerdictCache
    def initialize
      @value = nil
    end

    def cache_enabled?
      true
    end

    def read(_key)
      @value
    end

    def write(_key, value)
      @value = value
    end
  end

  def build_cr(fog, cache)
    cr = ForemanHyperv::Hyperv.new(name: 'cache-listing', url: 'http://node1.example.com:5985/wsman',
                                   user: 'u', password: 'p', caching_enabled: true)
    cr.stubs(:client).returns(fog)
    cr.stubs(:fresh_endpoint_client).returns(fog)
    cr.stubs(:cluster_verdict_cache).returns(cache)
    cr.stubs(:flap_pause)
    cr.stubs(:endpoint_serves_node?).returns(true)
    cr
  end

  def test_public_listing_reuses_node_names_for_distinct_filters_on_one_enumerable
    cache = VerdictCache.new
    fog = Fog.new([], node_names: ['node1.example.com'])
    cr = build_cr(fog, cache)
    listing = cr.vms

    listing.all(host: 'one.example.com')
    listing.all(host: 'two.example.com')

    assert_equal 1, fog.nodes_collection.calls, 'the adapter shares node names across filters'
    assert_equal 2, fog.servers_collection.calls, 'each filter still reads machine rows live'
  end

  def test_public_listing_keeps_unreadable_marker_when_the_endpoint_read_raises
    cache = VerdictCache.new
    fog = Fog.new([], nodes_error: Timeout::Error)
    cr = build_cr(fog, cache)
    fog.servers_collection.stubs(:all).raises(SocketError)

    assert_raises(SocketError) { cr.vms.all(host: 'one.example.com') }
    assert_equal :unreadable, cr.unreachable_cluster_computers
  end

  def test_public_listing_uses_a_warm_verdict_without_caching_machine_rows
    cache = VerdictCache.new
    rows = [Vm.new(id: '3323c48a-a1bb-4609-b25d-b02013bc701f', name: 'one.example.com')]
    cold_fog = Fog.new(rows)
    cold = build_cr(cold_fog, cache)

    assert_equal rows, cold.vms.all
    assert_equal 1, cold_fog.probe_calls

    warm_fog = Fog.new(rows)
    warm = build_cr(warm_fog, cache)

    assert_equal rows, warm.vms.all
    assert_equal 0, warm_fog.probe_calls, 'the cached verdict avoids a second membership probe'
    assert_equal 1, warm_fog.servers_collection.calls, 'machine rows remain a live listing read'
  end
end
