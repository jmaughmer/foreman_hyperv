# frozen_string_literal: true

require 'test_helper'
require 'active_support/test_case'

# The SCVMM fabric contract: the split-group cache (cold 1 shell, warm 0,
# a failed read never cached, the instance memo answering both), the typed
# readers over the sections, and the placement listings that answer from it.
# The id round-trip is pinned here: the id available_clusters emits resolves
# in available_storage_domains, the way the direct-mode cluster guid does.
# Every read that fails answers the empty listing — a placement guess is
# worse than an empty one.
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

# A cache double with a deterministic hash store and a fixed scope, so the
# cold/warm/failed budgets are counted, not inferred from a shared Rails cache.
class FakeFabricCache
  attr_reader :store, :writes

  def initialize
    @store = {}
    @writes = 0
  end

  def cache_enabled?
    true
  end

  def cache_scope
    'fabric-scope'
  end

  def read(key)
    @store[key]
  end

  def write(key, value)
    @store[key] = value
    @writes += 1
  end
end

# A fog double that counts the fabric reads, records the sections a read
# asked for, and can stand in for a failure.
class FabricFog
  attr_reader :calls, :section_calls

  def initialize(fabric: nil, error: nil)
    @fabric = fabric
    @error = error
    @calls = 0
    @section_calls = []
  end

  def get_scvmm_fabric(sections: nil)
    @calls += 1
    @section_calls << sections
    raise @error if @error

    @fabric
  end
end

# A Rails.cache double honoring the single-flight write, so the background
# refresh runs deterministically in the synchronous test mode whatever the
# environment's own store would do.
class FakeLockCache
  attr_reader :store

  delegate :delete, to: :store

  def initialize
    @store = {}
  end

  def read(key)
    @store[key]
  end

  def write(key, value, unless_exist: false, **_opts)
    return false if unless_exist && @store.key?(key)

    @store[key] = value
    true
  end
end

# A logger double that records the warnings, so the section decode's
# self-naming is asserted, not inferred.
class WarningRecorder
  attr_reader :warnings

  def initialize
    @warnings = []
  end

  def warn(message)
    @warnings << message.to_s
  end
end

class HypervScvmmFabricTest < ActiveSupport::TestCase
  alias assert_not refute

  CR_URL = 'http://vmm.example:5985/wsman'
  CLUSTER_ID = '7c9f4b2e-8a1d-4c6e-b3f0-5d8e2a1c9b44'

  # A provisional RFC 2606/5737 fabric: one cluster with two hosts and two
  # CSVs, one VM network. The remaining sections answer their empty shape.
  def fabric
    @fabric ||= {
      server: { name: 'scvmm.example.com', product_version: '10.25.0.0', fqdn: 'scvmm.example.com' },
      clusters: [{ id: CLUSTER_ID, name: 'hv-cluster.example.com', status: 'OK' }],
      hosts: [
        { id: 'a1b2c3d4-e5f6-4a7b-8c9d-0e1f2a3b4c5d', computer_name: 'node1',
          fqdn: 'node1.example.com', host_cluster_id: CLUSTER_ID },
        { id: 'b2c3d4e5-f6a7-4b8c-9d0e-1f2a3b4c5d6e', computer_name: 'node2',
          fqdn: 'node2.example.com', host_cluster_id: CLUSTER_ID }
      ],
      csvs: [
        { cluster_name: 'hv-cluster.example.com', name: 'Volume1', capacity: 100, free_space: 50 },
        { cluster_name: 'hv-cluster.example.com', name: 'Volume2', capacity: 200, free_space: 80 }
      ],
      vm_networks: [{ id: 'f6a7b8c9-d0e1-4f2a-3b4c-5d6e7f8091a2', name: 'lab-vlan-network' }]
    }
  end

  def build_scvmm_cr
    cr = ForemanHyperv::Hyperv.new(name: 'scvmm-cr', url: CR_URL, user: 'u', password: 'p')
    cr.hyperv_management_mode = 'scvmm'
    cr.stubs(:client).returns(FabricFog.new(fabric: fabric))
    cr.stubs(:logger).returns(stub('logger', warn: nil))
    cr
  end

  # ---- the groups: the split covers every section exactly once -------------------

  def test_the_two_groups_cover_every_fog_section_exactly_once
    assert_equal Fog::Hyperv::Utils::Scvmm::SECTIONS.sort,
                 (ForemanHyperv::ScvmmFabric::SLOW_SECTIONS + ForemanHyperv::ScvmmFabric::FAST_SECTIONS).sort,
                 'a section fog grows without a group here fails the gate'
  end

  # ---- the cache: cold 1, warm 0, fresh bypasses, failed never cached ------------

  def test_a_cold_read_costs_one_shell_and_a_warm_read_costs_none
    cr = build_scvmm_cr
    fake = FakeFabricCache.new
    fog = FabricFog.new(fabric: fabric)
    cr.stubs(:scvmm_fabric_cache).returns(fake)
    cr.stubs(:client).returns(fog)

    first = cr.scvmm_fabric
    second = cr.scvmm_fabric

    assert_equal 1, fog.calls, 'the cold read rides the wire once'
    assert_same first, second, 'the instance memo answers the warm read without a dial'
    assert_equal 2, fake.writes, 'one cold read writes both groups'
  end

  # The network pickers ask for sections of both groups at once.
  def test_section_reads_share_one_shell_and_warm_the_next_page
    fake = FakeFabricCache.new
    fog = FabricFog.new(fabric: fabric)
    pages = Array.new(2) do
      build_scvmm_cr.tap do |cr|
        cr.stubs(:scvmm_fabric_cache).returns(fake)
        cr.stubs(:client).returns(fog)
      end
    end

    pages.each do |cr|
      assert_equal fabric[:vm_networks], cr.scvmm_vm_networks
      assert_equal fabric[:clusters], cr.scvmm_clusters
    end

    assert_equal 1, fog.calls, 'a cold section read fills the cache, so the next page does not dial'
  end

  def test_a_fresh_read_bypasses_the_cache
    cr = build_scvmm_cr
    fake = FakeFabricCache.new
    fog = FabricFog.new(fabric: fabric)
    cr.stubs(:scvmm_fabric_cache).returns(fake)
    cr.stubs(:client).returns(fog)

    cr.scvmm_fabric(fresh: true)
    cr.scvmm_fabric(fresh: true)

    assert_equal 2, fog.calls, 'an explicit fresh read never rides a warm cache'
  end

  def test_a_failed_read_writes_nothing_and_the_instance_memoizes_it
    cr = build_scvmm_cr
    fake = FakeFabricCache.new
    fog = FabricFog.new(error: Fog::Hyperv::Errors::ServiceError.new('the read did not answer'))
    cr.stubs(:scvmm_fabric_cache).returns(fake)
    cr.stubs(:client).returns(fog)

    assert_raises(Fog::Hyperv::Errors::ServiceError) { cr.scvmm_fabric }
    assert_empty fake.store, 'a failed read writes nothing'
    assert_raises(Fog::Hyperv::Errors::ServiceError) { cr.scvmm_fabric }
    assert_equal 1, fog.calls, 'the failed read memoizes within the instance — no re-dial'

    # A fresh instance (the next page) re-reads rather than serving a poisoned key.
    other = build_scvmm_cr
    other.stubs(:scvmm_fabric_cache).returns(fake)
    other.stubs(:client).returns(FabricFog.new(fabric: fabric))
    assert_equal fabric, other.scvmm_fabric
    assert_equal 2, fake.writes
  end

  # ---- the split: one cold group reads only its own sections ----------------------

  def seed_group(cache, resource, group, data, age: 0)
    cache.store[resource.send(:scvmm_fabric_group_key, group)] =
      { fetched_at: Time.now.utc.to_f - age, scope: 'fabric-scope', data: data }
  end

  def test_one_cold_group_reads_only_its_sections_live
    cr = build_scvmm_cr
    fake = FakeFabricCache.new
    seed_group(fake, cr, :slow, { clusters: fabric[:clusters], hosts: fabric[:hosts] })
    fog = FabricFog.new(fabric: fabric)
    cr.stubs(:scvmm_fabric_cache).returns(fake)
    cr.stubs(:client).returns(fog)

    merged = cr.scvmm_fabric

    assert_equal [ForemanHyperv::ScvmmFabric::FAST_SECTIONS], fog.section_calls,
                 'the warm group answers the cache; only the cold group rides the wire'
    assert_equal fabric[:clusters], merged[:clusters]
    assert_equal fabric[:vm_networks], merged[:vm_networks]
  end

  def test_an_edited_scvmm_server_reads_the_fabric_again
    cr = build_scvmm_cr
    keys = [cr.send(:scvmm_fabric_group_key, :fast)]
    cr.hyperv_scvmm_server = 'vmm2.example.com'
    keys << cr.send(:scvmm_fabric_group_key, :fast)
    cr.hyperv_scvmm_port = '8101'
    keys << cr.send(:scvmm_fabric_group_key, :fast)

    assert_equal 3, keys.uniq.size
  end

  def test_an_aged_group_revalidates_in_the_background_past_the_fraction
    ForemanHyperv::BackgroundRead.synchronous = true
    cr = build_scvmm_cr
    fake = FakeFabricCache.new
    seed_group(fake, cr, :slow, { clusters: fabric[:clusters] })
    # The fast group past 80% of its TTL: served AND refreshed behind the scene.
    seed_group(fake, cr, :fast, { hosts: fabric[:hosts] }, age: 270)
    fog = FabricFog.new(fabric: fabric)
    cr.stubs(:scvmm_fabric_cache).returns(fake)
    cr.stubs(:client).returns(fog)
    relation = stub('relation')
    relation.stubs(:find).returns(cr)
    ComputeResource.stubs(:unscoped).returns(relation)
    previous_cache = Rails.cache
    Rails.cache = FakeLockCache.new

    begin
      cr.scvmm_fabric

      assert_equal [ForemanHyperv::ScvmmFabric::FAST_SECTIONS], fog.section_calls,
                   'only the aged group re-reads, its own sections only'
    ensure
      Rails.cache = previous_cache
      ForemanHyperv::BackgroundRead.synchronous = false
    end
  end

  def test_the_warm_probe_answers_from_the_groups_without_a_dial
    cr = build_scvmm_cr
    fake = FakeFabricCache.new
    fog = FabricFog.new(fabric: fabric)
    cr.stubs(:scvmm_fabric_cache).returns(fake)
    cr.stubs(:client).returns(fog)

    assert_not cr.scvmm_fabric_warm?
    cr.scvmm_fabric

    assert cr.scvmm_fabric_warm?, 'the instance memo answers the probe without a dial'
  end

  # ---- the typed readers ---------------------------------------------------------

  def test_the_typed_readers_answer_their_section
    cr = build_scvmm_cr
    cr.stubs(:scvmm_fabric).returns(fabric)

    assert_equal 'scvmm.example.com', cr.scvmm_server[:name]
    assert_equal 1, cr.scvmm_clusters.size
    assert_equal 2, cr.scvmm_hosts.size
    assert_equal 2, cr.scvmm_csvs.size
    assert_equal 1, cr.scvmm_vm_networks.size
  end

  def test_a_section_the_answer_omits_decodes_to_its_empty_shape
    cr = build_scvmm_cr
    cr.stubs(:scvmm_fabric).returns(server: {}, clusters: [])

    assert_empty cr.scvmm_csvs
    assert_empty cr.scvmm_vm_networks
    assert_empty cr.scvmm_hosts
  end

  def test_a_section_the_answer_omits_names_itself_in_the_log
    cr = build_scvmm_cr
    recorder = WarningRecorder.new
    cr.stubs(:logger).returns(recorder)
    cr.stubs(:scvmm_fabric).returns(server: {}, clusters: [])

    assert_empty cr.scvmm_csvs
    assert_empty cr.scvmm_vm_networks

    assert_equal 2, recorder.warnings.size, 'every omitted section names itself — the silent empty masked one'
    assert(recorder.warnings.all? { |w| w.include?('scvmm-cr') }, 'the warning names the resource')
    assert(recorder.warnings.any? { |w| w.include?('csvs') })
    assert(recorder.warnings.any? { |w| w.include?('vm_networks') })
  end

  # ---- available_clusters --------------------------------------------------------

  def test_available_clusters_maps_the_fabric_and_counts_its_hosts
    cr = build_scvmm_cr
    cr.stubs(:scvmm_fabric).returns(fabric)

    clusters = cr.available_clusters

    assert_equal 1, clusters.size
    assert_equal 'hv-cluster.example.com', clusters.first.name
    assert_equal CLUSTER_ID, clusters.first.id
    assert_equal 2, clusters.first.num_host
  end

  # ---- available_networks --------------------------------------------------------

  def test_available_networks_answers_the_fabric_vm_networks
    cr = build_scvmm_cr
    cr.stubs(:scvmm_fabric).returns(fabric)

    networks = cr.available_networks

    assert_equal 1, networks.size
    assert_equal 'lab-vlan-network', networks.first.name
    assert_equal 'f6a7b8c9-d0e1-4f2a-3b4c-5d6e7f8091a2', networks.first.id
  end

  # ---- available_storage_domains + the id round-trip -----------------

  def test_available_storage_domains_answers_the_cluster_csvs
    cr = build_scvmm_cr
    cr.stubs(:scvmm_fabric).returns(fabric)

    domains = cr.available_storage_domains(CLUSTER_ID)

    assert_equal %w[Volume1 Volume2], domains.map(&:name)
    assert_equal 100, domains.first.capacity
    assert_equal 50, domains.first.freespace
  end

  def test_the_id_available_clusters_emits_round_trips_through_storage_domains
    cr = build_scvmm_cr
    cr.stubs(:scvmm_fabric).returns(fabric)

    emitted = cr.available_clusters.first.id

    assert_equal %w[Volume1 Volume2], cr.available_storage_domains(emitted).map(&:name),
                 'core passes the available_clusters id into available_storage_domains'
  end

  def test_available_storage_domains_resolves_by_cluster_name_too
    cr = build_scvmm_cr
    cr.stubs(:scvmm_fabric).returns(fabric)

    assert_equal %w[Volume1 Volume2], cr.available_storage_domains('hv-cluster.example.com').map(&:name)
  end

  def test_a_blank_or_unknown_cluster_id_answers_no_domains
    cr = build_scvmm_cr
    cr.stubs(:scvmm_fabric).returns(fabric)

    assert_empty cr.available_storage_domains(nil)
    assert_empty cr.available_storage_domains('')
    assert_empty cr.available_storage_domains('no-such-cluster')
  end

  # ---- the placement helpers: the machine's host row and cluster name ------------

  def test_the_host_row_and_cluster_name_answer_from_the_fabric
    cr = build_scvmm_cr
    cr.stubs(:scvmm_fabric).returns(fabric)
    vm = stub('vm', computer_name: 'node1')

    host = cr.scvmm_host_row_for_vm(vm)

    assert_equal 'node1', host[:computer_name]
    assert_equal 'hv-cluster.example.com', cr.scvmm_cluster_name_for_vm(vm)
    assert_equal 'hv-cluster.example.com', cr.scvmm_cluster_name_for_host(host)
  end

  def test_a_host_is_found_by_its_short_and_by_its_full_name
    cr = build_scvmm_cr
    cr.stubs(:scvmm_fabric).returns(fabric)

    ['node2', 'NODE2', 'node2.example.com', 'Node2.Example.com.'].each do |name|
      vm = stub('vm', computer_name: name)

      assert_equal 'node2', cr.scvmm_host_row_for_vm(vm)&.fetch(:computer_name), name
      assert_equal 'hv-cluster.example.com', cr.scvmm_cluster_name_for_vm(vm), name
    end
  end

  def test_a_full_name_wins_over_a_host_of_another_domain
    cr = build_scvmm_cr
    hosts = [{ computer_name: 'node1', fqdn: 'node1.other.example.com' },
             { computer_name: 'node1', fqdn: 'node1.example.com' }]
    cr.stubs(:scvmm_fabric).returns(fabric.merge(hosts: hosts))

    assert_equal hosts.last, cr.scvmm_host_row_for_vm(stub('vm', computer_name: 'node1.example.com'))
    assert_nil cr.scvmm_host_row_for_vm(stub('vm', computer_name: ' '))
  end

  def test_a_machine_the_fabric_cannot_place_answers_nil_never_a_guess
    cr = build_scvmm_cr
    cr.stubs(:scvmm_fabric).returns(fabric)

    assert_nil cr.scvmm_host_row_for_vm(stub('vm', computer_name: 'node9'))
    assert_nil cr.scvmm_cluster_name_for_vm(stub('vm', computer_name: ''))
  end

  # ---- fail-open: a read that fails answers the empty listing --------------------

  def test_a_fabric_that_cannot_be_read_answers_the_empty_listings
    cr = build_scvmm_cr
    cr.stubs(:scvmm_fabric).raises(Fog::Hyperv::Errors::ServiceError.new('no answer'))

    assert_empty cr.available_clusters
    assert_empty cr.available_networks
    assert_empty cr.available_storage_domains(CLUSTER_ID)
    assert_nil cr.scvmm_host_row_for_vm(stub('vm', computer_name: 'node1'))
    assert_nil cr.scvmm_cluster_name_for_vm(stub('vm', computer_name: 'node1'))
  end
end
