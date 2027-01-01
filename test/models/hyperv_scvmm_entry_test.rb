# frozen_string_literal: true

require 'test_helper'
require 'active_support/test_case'
require 'ostruct'
require_relative '../support/fake_cache_store'

# The SCVMM side of the calls that ModeDispatch routes; the direct side is covered
# by the rest of the suite. These pin: the capabilities withhold :image until the
# image builds land, the connection
# probe is the server-info read and never Get-VMHost WQL, the lifecycle verbs
# delegate to the SCVMM concerns, the new-machine preview answers the unsaved
# machine without ever refusing placement (the scope is the create gate's),
# the listing is one shell with no per-node fan-out, the find-by-uuid read
# resolves either GUID and warms the cluster route with the owning node's
# FQDN, a live ride answers with the proxy before any dial, the real reads
# stay indexed single-VM lookups, and the resource class stays at its
# 400-line cap.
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

# A fog double that scripts the listing/lookup read (an Array lists, a Hash of
# id=>row looks up, a miss raises the D3 sentinel), the servers collection it
# answers, and the model builder, so the one-shell budget and the route warm
# are counted, not inferred.
class ScvmmFogDouble
  attr_reader :listing_calls, :last_scvmm_id

  def initialize(rows:, servers:)
    @rows = rows
    @servers = servers
    @listing_calls = 0
  end

  def get_scvmm_vm(id: nil, scvmm_id: nil)
    @listing_calls += 1
    @last_scvmm_id = scvmm_id
    return @rows unless id

    row = @rows[id]
    raise Fog::Errors::NotFound, "no virtual machine matches #{id}" if row.nil?

    row
  end

  # The fog servers collection: it answers .new(row) (the lookup's model
  # builder) and the listing dispatch reads through it.
  def servers(_attrs = {})
    @servers
  end
end

class ScvmmServersDouble
  def new(row)
    OpenStruct.new(name: row[:name], id: row[:id])
  end
end

class HypervScvmmEntryTest < ActiveSupport::TestCase
  alias assert_not refute

  CR_URL = 'http://vmm.example:5985/wsman'

  def setup
    unless FOREMAN_BOOT || (defined?(Rails) && Rails.application)
      skip 'Needs a booted Foreman (rake test:plugins): these cover the SCVMM entry branches.'
    end
    begin
      require 'mocha/minitest'
    rescue LoadError
      skip 'mocha is not available outside the Foreman bundle.'
    end
  end

  def build_scvmm_cr
    cr = ForemanHyperv::Hyperv.new(name: 'scvmm-cr', url: CR_URL, user: 'u', password: 'p')
    cr.hyperv_management_mode = 'scvmm'
    cr.stubs(:client).returns(mock('fog'))
    cr
  end

  def build_direct_cr
    ForemanHyperv::Hyperv.new(name: 'direct-cr', url: CR_URL, user: 'u', password: 'p')
  end

  # ---- capabilities: the image surface stays withheld until the builds land ----

  def test_capabilities_withhold_image_until_the_image_builds_land
    cr = build_scvmm_cr
    assert_equal %i[build bootdisk], cr.capabilities
    refute_includes cr.capabilities, :image
  end

  def test_capabilities_in_direct_mode_are_unchanged
    assert_equal %i[build bootdisk], build_direct_cr.capabilities
  end

  # ---- the connection probe is the server-info read -----------------------------

  def test_connection_error_probes_server_info_in_scvmm_mode
    cr = build_scvmm_cr
    fog = mock('fog')
    fog.expects(:get_scvmm_server_info).returns(name: 'vmm', product_version: '10.0')
    cr.stubs(:client).returns(fog)

    assert_nil cr.connection_error
  end

  def test_connection_error_flags_an_empty_server_info_answer
    cr = build_scvmm_cr
    fog = mock('fog')
    fog.expects(:get_scvmm_server_info).returns({})
    cr.stubs(:client).returns(fog)

    refute_nil cr.connection_error
  end

  def test_connection_error_surfaces_a_probe_failure_as_its_message
    cr = build_scvmm_cr
    fog = mock('fog')
    fog.expects(:get_scvmm_server_info).raises(Fog::Hyperv::Errors::ServiceError, 'no answer')
    cr.stubs(:client).returns(fog)

    assert_equal 'no answer', cr.connection_error
  end

  # ---- the lifecycle verbs delegate to the SCVMM concerns -----------------------

  def test_create_vm_delegates_to_the_lifecycle_concern
    cr = build_scvmm_cr
    attr = { name: 'vm-1' }
    cr.stubs(:scvmm_create_vm).with(attr).returns('built')

    assert_equal 'built', cr.create_vm(attr)
  end

  def test_save_vm_delegates_to_the_lifecycle_concern
    cr = build_scvmm_cr
    cr.stubs(:scvmm_save_vm).with('a1b2c3d4-e5f6-4a7b-8c9d-0e1f2a3b4c5d', { name: 'x' }).returns('saved')

    assert_equal 'saved', cr.save_vm('a1b2c3d4-e5f6-4a7b-8c9d-0e1f2a3b4c5d', name: 'x')
  end

  def test_destroy_vm_delegates_to_the_lifecycle_concern
    cr = build_scvmm_cr
    uuid = 'a1b2c3d4-e5f6-4a7b-8c9d-0e1f2a3b4c5d'
    cr.stubs(:scvmm_destroy_vm).with(uuid).returns(true)

    assert cr.destroy_vm(uuid)
  end

  def test_new_vm_answers_the_unsaved_machine_in_scvmm_mode
    cr = build_scvmm_cr
    fog = mock('fog')
    fog.expects(:get_scvmm_server_info).returns(name: 'vmm', product_version: '10.0')
    built = nil
    servers = mock('servers')
    servers.expects(:new).with do |attrs|
      built = attrs
      true
    end.returns(OpenStruct.new(name: 'vm-1', network_adapters: [], hard_drives: []))
    fog.expects(:servers).returns(servers)
    cr.stubs(:client).returns(fog)

    vm = cr.new_vm(name: 'vm-1', cloud_id: 'a1b2c3d4-e5f6-4a7b-8c9d-0e1f2a3b4c5d',
                   placement_path: 'C:\\ClusterStorage\\Volume1\\vm-1')

    refute_nil vm, 'the preview answers the unsaved machine'
    assert_equal 'vm-1', built[:name]
    assert_equal 2, built[:generation], 'the instance defaults ride the preview'
    assert_nil built[:id]
  end

  def test_the_preview_never_refuses_placement
    cr = build_scvmm_cr
    fog = mock('fog')
    fog.stubs(:get_scvmm_server_info).returns(name: 'vmm')
    servers = mock('servers')
    servers.stubs(:new).returns(OpenStruct.new(name: 'vm-1', network_adapters: [], hard_drives: []))
    fog.stubs(:servers).returns(servers)
    cr.stubs(:client).returns(fog)

    # A cloud-only, group-only, or host-only preview all render: the placement
    # scope (cloud xor host group, the fabric membership) is the create gate's.
    assert_nothing_raised do
      cr.new_vm(name: 'vm-1', cloud_id: 'a1b2c3d4-e5f6-4a7b-8c9d-0e1f2a3b4c5d')
    end
    assert_nothing_raised do
      cr.new_vm(name: 'vm-1', host_group_id: 'c3d4e5f6-a7b8-4c9d-0e1f-2a3b4c5d6e7f')
    end
    assert_nothing_raised do
      cr.new_vm(name: 'vm-1', vm_host: 'node1')
    end
  end

  def test_new_vm_answers_nil_when_the_probe_fails
    cr = build_scvmm_cr
    fog = mock('fog')
    fog.expects(:get_scvmm_server_info).returns({})
    fog.expects(:servers).never
    cr.stubs(:client).returns(fog)

    assert_nil cr.new_vm(name: 'vm-1'), 'core\'s contract: a failed connection answers nil'
  end

  def test_new_vm_in_direct_mode_answers_super_untouched
    cr = build_direct_cr
    # The direct arm never dials the SCVMM probe: the connection probe is the
    # endpoint's own report, and the preview answers through core's contract.
    # The cache is stubbed off so the proof is the delegation, not the cache.
    fog = mock('fog')
    fog.expects(:get_scvmm_server_info).never
    hosts = mock('hosts')
    hosts.expects(:first).returns(stub(attributes: { name: 'hv.example.com' }))
    fog.expects(:hosts).returns(hosts)
    servers = mock('servers')
    servers.expects(:new).returns(OpenStruct.new(name: 'vm-1'))
    fog.expects(:servers).returns(servers)
    cr.stubs(:client).returns(fog)
    cr.stubs(:cache).returns(stub(cache_enabled?: false))
    # A name-only placement names no cluster, so the placement gate reads no
    # listing; endpoint_cluster is stubbed so that is deterministic, not a dial.
    cr.stubs(:endpoint_cluster).returns(nil)

    vm = cr.new_vm(name: 'vm-1')
    refute_nil vm, 'the direct preview answers through the class body untouched'
  end

  # ---- the 400-line cap on the resource class -----------------------------------

  def test_hyperv_rb_stays_at_its_line_cap
    path = ForemanHyperv::Engine.root.join('app', 'models', 'foreman_hyperv', 'hyperv.rb')
    lines = path.read.each_line.count

    assert_operator lines, :<=, 400,
                    "hyperv.rb is #{lines} lines — the SCVMM mode branches ride the prepended entry, " \
                    'the class body stays at its cap'
  end

  # ---- the listing is one shell, no per-node fan-out ----------------------------

  def test_vms_answers_the_fog_collection_and_defers_the_listing_to_it
    cr = build_scvmm_cr
    servers_double = ScvmmServersDouble.new
    fog = ScvmmFogDouble.new(rows: {}, servers: servers_double)
    cr.stubs(:client).returns(fog)

    listed = cr.vms

    assert_same servers_double, listed, 'the SCVMM listing answers the fog servers collection'
    assert_equal 0, fog.listing_calls, 'the listing rides the collection lazily (the get_vm dispatch), not the call'
  end

  # ---- the find-by-uuid read: D3 lookup, route warm, miss contract --------------

  def test_find_vm_by_uuid_resolves_and_warms_the_route_from_the_warm_fabric
    cr = build_scvmm_cr
    guid = 'a1b2c3d4-e5f6-4a7b-8c9d-0e1f2a3b4c5d'
    row = { id: guid, scvmm_id: 'scvmm-1', name: 'vm-1', computer_name: 'node1', state: :Running }
    fog = ScvmmFogDouble.new(rows: { guid => row }, servers: ScvmmServersDouble.new)
    cr.stubs(:client).returns(fog)
    cache = TestSupport::FakeCacheStore.new
    warm = { fetched_at: Time.now.utc.to_f, scope: 's',
             data: { hosts: [{ computer_name: 'node1', fqdn: 'node1.example.com' }] } }
    cache.store[cr.send(:scvmm_fabric_group_key, :fast)] = warm
    cr.stubs(:scvmm_fabric_cache).returns(cache)
    cr.expects(:cache_cluster_route).with(guid, 'node1.example.com')

    assert_equal 'vm-1', cr.find_vm_by_uuid(guid).name
  end

  def test_the_owner_name_is_found_by_either_form
    cr = build_scvmm_cr
    cr.stubs(:scvmm_warm_hosts).returns([{ computer_name: 'node1', fqdn: 'node1.example.com' }])

    %w[node1 NODE1.example.com].each do |name|
      assert_equal 'node1.example.com', cr.send(:scvmm_owner_fqdn, name)
    end
    assert_equal 'node9', cr.send(:scvmm_owner_fqdn, 'node9')
  end

  def test_the_route_warm_reads_only_the_warm_fabric_and_falls_back_to_the_machines_name
    cr = build_scvmm_cr
    guid = 'a1b2c3d4-e5f6-4a7b-8c9d-0e1f2a3b4c5e'
    row = { id: guid, scvmm_id: 'scvmm-1', name: 'vm-1', computer_name: 'node1' }
    fog = ScvmmFogDouble.new(rows: { guid => row }, servers: ScvmmServersDouble.new)
    # A cold fabric never rides a find — the route answers the machine's own name.
    fog.expects(:get_scvmm_fabric).never
    cr.stubs(:client).returns(fog)
    cr.expects(:cache_cluster_route).with(guid, 'node1')

    cr.find_vm_by_uuid(guid)
  end

  def test_find_vm_by_uuid_answers_record_not_found_on_a_miss
    cr = build_scvmm_cr
    guid = 'b2c3d4e5-f6a7-4b8c-9d0e-1f2a3b4c5d6e'
    fog = ScvmmFogDouble.new(rows: {}, servers: ScvmmServersDouble.new)
    cr.stubs(:client).returns(fog)

    assert_raises(ActiveRecord::RecordNotFound) { cr.find_vm_by_uuid(guid) }
  end

  # ---- the ride answers before any dial, and the real reads stay indexed ------------

  def test_find_vm_by_uuid_answers_a_live_ride_with_the_ride_proxy
    cr = build_scvmm_cr
    guid = 'c3d4e5f6-a7b8-4c9d-0e1f-2a3b4c5d6e7f'
    fog = ScvmmFogDouble.new(rows: {}, servers: ScvmmServersDouble.new)
    cr.stubs(:client).returns(fog)
    cr.bootdisk_ride.stubs(:active?).with(guid).returns({ 'storage_id' => nil })

    machine = cr.find_vm_by_uuid(guid)

    assert_instance_of ForemanHyperv::BootdiskRideMachine, machine,
                       'the ride knows the machine without asking the control plane'
    assert_equal 0, fog.listing_calls, 'zero dials while the build wait rides'
  end

  def test_find_real_vm_by_uuid_is_the_indexed_single_lookup
    cr = build_scvmm_cr
    guid = 'd4e5f6a7-b8c9-4d0e-af1a-2b3c4d5e6f70'
    row = { id: guid, scvmm_id: 'scvmm-2', name: 'vm-2', computer_name: 'node1', state: :Running }
    fog = ScvmmFogDouble.new(rows: { guid => row }, servers: ScvmmServersDouble.new)
    cr.stubs(:client).returns(fog)
    cr.stubs(:scvmm_hosts).returns([{ computer_name: 'node1', fqdn: 'node1.example.com' }])
    cr.stubs(:cache_cluster_route)

    assert_equal 'vm-2', cr.find_real_vm_by_uuid(guid).name
    assert_equal 1, fog.listing_calls, 'one indexed read — never a fleet scan, never a cluster route'
  end

  def test_find_vm_for_change_is_the_indexed_lookup_too
    cr = build_scvmm_cr
    guid = 'e5f6a7b8-c9d0-4e1f-8b2c-3d4e5f6a7b8c'
    row = { id: guid, scvmm_id: 'scvmm-3', name: 'vm-3', computer_name: 'node1', state: :Running }
    fog = ScvmmFogDouble.new(rows: { guid => row }, servers: ScvmmServersDouble.new)
    cr.stubs(:client).returns(fog)
    cr.stubs(:scvmm_hosts).returns([{ computer_name: 'node1', fqdn: 'node1.example.com' }])
    cr.stubs(:cache_cluster_route)

    assert_equal 'vm-3', cr.find_vm_for_change(guid).name
    assert_equal 1, fog.listing_calls
  end

  def test_the_real_reads_answer_record_not_found_on_a_miss
    cr = build_scvmm_cr
    fog = ScvmmFogDouble.new(rows: {}, servers: ScvmmServersDouble.new)
    cr.stubs(:client).returns(fog)

    assert_raises(ActiveRecord::RecordNotFound) { cr.find_real_vm_by_uuid('f6a7b8c9-d0e5-4f2a-9c3d-4e5f6a7b8c9d') }
    assert_raises(ActiveRecord::RecordNotFound) { cr.find_vm_for_change('f6a7b8c9-d0e5-4f2a-9c3d-4e5f6a7b8c9d') }
  end

  # ---- the connection probe: a warm fabric already proved the control plane -----

  def test_connection_error_answers_nil_when_the_fabric_is_warm
    cr = build_scvmm_cr
    fog = mock('fog')
    fog.expects(:get_scvmm_server_info).never
    cr.stubs(:client).returns(fog)
    cr.stubs(:scvmm_fabric_warm?).returns(true)

    assert_nil cr.connection_error, 'a warm fabric answers the probe without a second dial'
  end

  # ---- the status window: the badge's timeout answers the stand-in, never a dial -

  def test_the_status_window_answers_the_power_machine_before_any_dial
    cr = build_scvmm_cr
    guid = 'a1b2c3d4-e5f6-4a7b-8c9d-0e1f2a3b4c60'
    fog = mock('fog')
    fog.expects(:get_scvmm_vm).never
    cr.stubs(:client).returns(fog)

    machine = nil
    ForemanHyperv::StatusWindow.open { machine = cr.find_vm_by_uuid(guid) }

    assert_instance_of ForemanHyperv::StatusMachine, machine,
                       'the badge\'s timeout answers the window stand-in, never a per-VM dial'
  end

  # ---- the cached-SCVMM-ID hint: fills from every read, rides every lookup ------

  def test_the_lookup_passes_the_cached_hint_and_the_read_remembers_the_answer
    previous_cache = Rails.cache
    Rails.cache = TestSupport::FakeCacheStore.new
    begin
      cr = build_scvmm_cr
      guid = 'a1b2c3d4-e5f6-4a7b-8c9d-0e1f2a3b4c5f'
      row = { id: guid, scvmm_id: 'scvmm-9', name: 'vm-9' }
      fog = ScvmmFogDouble.new(rows: { guid => row }, servers: ScvmmServersDouble.new)
      cr.stubs(:client).returns(fog)

      cr.find_vm_by_uuid(guid)
      assert_nil fog.last_scvmm_id, 'the cold lookup carries no hint'

      cr.find_vm_by_uuid(guid)
      assert_equal 'scvmm-9', fog.last_scvmm_id, 'the remembered answer rides the next lookup'
    ensure
      Rails.cache = previous_cache
    end
  end

  # ---- core's REST listing parity -----------------------------------------------

  def test_available_resource_pools_answers_empty
    cr = build_scvmm_cr

    assert_equal [], cr.available_resource_pools('c1')
  end

  def test_unscoped_available_storage_domains_answers_storage_classifications
    cr = build_scvmm_cr
    cr.stubs(:scvmm_storage_classifications).returns(
      [{ id: 'sc-1', name: 'Fast', capacity: 100, free_space: 50 }]
    )

    domains = cr.available_storage_domains(nil)

    assert_equal ['Fast'], domains.map(&:name)
    assert_equal ['sc-1'], domains.map(&:id)
    assert_equal [100], domains.map(&:capacity)
    assert_equal [50], domains.map(&:freespace)
  end

  def test_available_networks_forwards_the_cluster_id
    cr = build_scvmm_cr
    cr.expects(:scvmm_available_networks).with('c1').returns(:networks)
    cr.expects(:direct_available_networks).never

    assert_equal :networks, cr.available_networks('c1')
  end

  # ---- the compute attributes: the owners read the machine's own row --------------

  def test_the_compute_attributes_read_the_scvmm_owners_from_the_machine_s_own_row
    cr = build_scvmm_cr
    cr.stubs(:client).returns(mock('fog'))
    # The cluster's role listing is the direct mechanism this path never dials.
    cr.expects(:cluster_preferred_owners_for).never
    vm = stub('vm', id: 'a1b2c3d4-e5f6-4a7b-8c9d-0e1f2a3b4c61', name: 'vm-1', computer_name: 'node1',
                    attributes: { id: 'a1b2c3d4-e5f6-4a7b-8c9d-0e1f2a3b4c61', name: 'vm-1',
                                  computer_name: 'node1', generation: 2, dynamic_memory_enabled: false,
                                  memory_maximum: 1_073_741_824, memory_minimum: 536_870_912,
                                  memory_startup: 536_870_912, notes: 'owners', processor_count: 1,
                                  highly_available: true, host_cluster_name: 'cluster-1' },
                    hard_drives: [], interfaces: [],
                    foreman_firmware_type: 'uefi', tpm_enabled: false,
                    path: 'C:\\ClusterStorage\\Volume1\\vm-1',
                    preferred_owners: %w[node1 node2])
    vm.expects(:load_display_summary!).once.returns(false)

    attrs = cr.vm_compute_attributes(vm)

    assert_equal %w[node1 node2], attrs[:preferred_owners]
    assert_equal true, attrs[:highly_available], 'the HA select hydrates from the row'
    assert_equal 'cluster-1', attrs[:host_cluster_name], 'the owner list names the machine\'s cluster'
    assert_equal 'C:\\ClusterStorage\\Volume1\\vm-1', attrs[:placement_path],
                 'the machine\'s own placement rides back (a blank-path create\'s pick included)'
  end
end
