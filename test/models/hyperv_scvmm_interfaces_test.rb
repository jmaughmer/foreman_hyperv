# frozen_string_literal: true

require 'test_helper'
require 'active_support/test_case'
require_relative '../support/scvmm_lifecycle_double'

# The seven fail-closed NIC gates, driven through the public create/save
# surface (the gates are protected; the suite pins them where the operator
# reaches them). Every gate refuses BEFORE any wire — the compound create is
# never called for a refused intent — and every grant couples the way the
# probe records it: Grant-SCMACAddress targets an ALREADY-CREATED adapter,
# the Static IP grant carries Foreman's address first (D7), and a removal or
# a re-pool revokes the granted addresses before it touches the adapter. The
# grants ride the job wait's finisher (the create only hands off — the wire
# never answers a completed machine): the suite captures the composed NIC
# intent from the handoff and drives the finisher that completes the wait.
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

class HypervScvmmInterfacesTest < ActiveSupport::TestCase
  alias assert_not refute

  CR_URL = 'http://vmm.example:5985/wsman'
  VM_GUID = '6cc7ff7b-2d34-4b52-8f97-5f0fef77e04e'
  SCVMM_ID = '0f9e8d7c-6b5a-4938-2c1b-0a9f8e7d6c5b'
  CLOUD_ID = 'a1b2c3d4-e5f6-4a7b-8c9d-0e1f2a3b4c5d'
  GROUP_ID = '8b9c0d1e-2f3a-4b4c-5d6e-7f8091a2b3c4'
  NETWORK_ID = '1a2b3c4d-5e6f-4a7b-8c9d-0e1f2a3b4c5d'
  OTHER_NETWORK_ID = '1b3c5d7e-9f0a-4c2b-1d3e-5f7a9b1c3d5e'
  SUBNET_ID = '2b3c4d5e-6f7a-4b8c-9d0e-1f2a3b4c5d6e'
  OTHER_SUBNET_ID = '2c4d6e8f-0a1b-4c3d-2e5f-7a9b1c3d5e7f'
  SWITCH_ID = '3c4d5e6f-7a8b-4c9d-0e1f-2a3b4c5d6e7f'
  OTHER_SWITCH_ID = '4d5e6f7a-8b9c-4a2b-9c3d-5e6f708192a3'
  PORT_CLASS_ID = '4d5e6f7a-8b9c-4d0e-1f2a-3b4c5d6e7f80'
  OTHER_PORT_CLASS_ID = '4e6f8a0b-9c1d-4e2f-3a4b-5c6d7e8f9012'
  MAC_POOL_ID = '5e6f7a8b-9c0d-4e1f-2a3b-4c5d6e7f8091'
  MAC_POOL_2_ID = '6e7f8091-a2b3-4c4d-5e6f-708192a3b4c5'
  TEMPLATE_ID = '4c5d6e7f-8091-4a2b-3c4d-5e6f708192a3'
  PROFILE_ID = '5d6e7f80-91a2-4b3c-4d5e-6f708192a3b4'
  IP_POOL_ID = '6f7a8b9c-0d1e-4f2a-3b4c-5d6e7f8091a2'
  IP_POOL_2_ID = '7a8b9c0d-1e2f-4a3b-4c5d-6e7f8091a2b3'
  ADAPTER_ID = '3a4b5c6d-7e8f-4091-a2b3-c4d5e6f70819'
  EXPLICIT_MAC = '00-16-D3-CC-00-1A'

  def setup
    unless FOREMAN_BOOT || (defined?(Rails) && Rails.application)
      skip 'Needs a booted Foreman (rake test:plugins): these cover the SCVMM NIC gates.'
    end
    begin
      require 'mocha/minitest'
    rescue LoadError
      skip 'mocha is not available outside the Foreman bundle.'
    end
    @previous_cache = Rails.cache
    Rails.cache = ActiveSupport::Cache::MemoryStore.new
    # One layer below async_task, so an expectation on async_task stays as strict. A real
    # task would run on behind the next tests and hold the database connections they need.
    ForemanTasks.stubs(:trigger_task).returns(stub(id: nil))
  end

  def teardown
    Rails.cache = @previous_cache if defined?(@previous_cache) && @previous_cache
  end

  def build_scvmm_cr(answers = {}, fabric = {})
    cr = ForemanHyperv::Hyperv.new(name: 'scvmm-cr', url: CR_URL, user: 'u', password: 'p')
    cr.hyperv_management_mode = 'scvmm'
    cr.stubs(:client).returns(TestSupport::ScvmmLifecycleFogDouble.new(answers))
    # The create's avoid list reads every MAC Foreman knows: the default
    # answers an empty table, and the avoid tests override it.
    nic_relation = stub('nic-relation')
    nic_relation.stubs(:not).returns(nic_relation)
    nic_relation.stubs(:pluck).returns([])
    Nic::Base.stubs(:where).returns(nic_relation)
    fabric_defaults = {
      scvmm_clouds: [{ id: CLOUD_ID, name: 'cloud-1', host_group_ids: [] }],
      scvmm_vm_networks: [{ id: NETWORK_ID, name: 'net-1', isolation_type: 'NoIsolation' }],
      scvmm_vm_subnets: [{ id: SUBNET_ID, name: 'subnet-1', vm_network_id: NETWORK_ID, subnet_vlans: [100] }],
      scvmm_logical_switches: [{ id: SWITCH_ID, name: 'switch-1' }],
      scvmm_port_classifications: [{ id: PORT_CLASS_ID, name: 'pc-1' }],
      scvmm_mac_pools: [{ id: MAC_POOL_ID, name: 'mac-pool-1', available_addresses: 100 }],
      scvmm_ip_pools: [{ id: IP_POOL_ID, name: 'ip-pool-1', vm_subnet_id: SUBNET_ID,
                         available_addresses: 10, is_ipv6: false }],
      scvmm_hosts: [], scvmm_host_groups: [], scvmm_vm_templates: [],
      scvmm_hardware_profiles: [], scvmm_storage_classifications: []
    }
    merged = fabric_defaults.merge(fabric)
    merged.each { |reader, values| cr.stubs(reader).returns(values) }
    cr.stubs(:drop_cluster_route)
    cr.bootdisk_ride.stubs(:abandon)
    cr
  end

  def completed_answer
    { vm: { id: VM_GUID, scvmm_id: SCVMM_ID, name: 'vm-1', state: :Running },
      job: { id: '2f3a4b5c-6d7e-4f80-91a2-b3c4d5e6f708', name: 'create', status: 'Completed' },
      completed: true }
  end

  # The create hands off: the composed NIC intent rides the wait's input —
  # capture it, then drive the finisher the wait's completion calls.
  def handoff_interfaces(cr, attrs)
    input = nil
    ForemanTasks.expects(:async_task).with do |klass, wait_input|
      input = wait_input
      klass == ForemanHyperv::ScvmmJobWait
    end
    cr.create_vm(attrs)
    input[:interfaces]
  end

  def finish_wait(cr, interfaces)
    Rails.cache.delete(cr.scvmm_job_completion.ready_key(SCVMM_ID))
    ForemanHyperv::ScvmmJobCompletion.new(cr).finish(
      SCVMM_ID, start_after: false, interfaces: interfaces, host_expected: false, vm_name: 'vm-1'
    )
  end

  # The finisher's host lookup finds nothing: a bare resource create has no
  # committed row, and the wait's host expectation is off — the reconcile
  # skips with a warning and the finish call still rides.
  def stub_uncommitted_host(cr)
    cr.stubs(:sleep)
    relation = mock('relation')
    relation.stubs(:first).returns(nil)
    Host::Managed.stubs(:where).returns(relation)
  end

  # The finisher's identity lookup answers the machine's row.
  def finisher_answers
    { get_scvmm_vm: { SCVMM_ID => { id: VM_GUID, scvmm_id: SCVMM_ID, name: 'vm-1' } } }
  end

  # The NIC intent rides the row (or its compute_attributes block — the gate
  # reads either); this builder takes the row shape.
  def create_attrs(nic = {}, overrides = {})
    {
      name: 'vm-1',
      cloud_id: CLOUD_ID,
      placement_path: 'C:\\ClusterStorage\\Volume1\\vm-1',
      generation: 2,
      memory_startup: 2 * 1024 * 1024 * 1024,
      processor_count: 2,
      start: false,
      interfaces_attributes: { '0' => nic }
    }.merge(overrides)
  end

  def test_a_failed_fabric_read_refuses_rather_than_guessing
    cr = build_scvmm_cr
    cr.stubs(:scvmm_vm_networks).raises(Fog::Hyperv::Errors::ServiceError, 'the fabric read dropped')

    assert_raises(Fog::Hyperv::Errors::ServiceError) do
      cr.create_vm(create_attrs(vm_network_id: NETWORK_ID))
    end
    assert_equal 0, cr.client.call_count(:new_scvmm_vm)
  end

  def test_a_failed_post_create_finish_leaves_the_machine_and_re_raises
    cr = build_scvmm_cr(new_scvmm_vm: completed_answer,
                        **finisher_answers,
                        finish_scvmm_vm: Fog::Hyperv::Errors::ServiceError.new('the finisher dropped'))
    interfaces = handoff_interfaces(cr, create_attrs(mac_address_pool_id: MAC_POOL_ID))
    stub_uncommitted_host(cr)

    # The grants ride the wait's ONE finish call: a failed finish re-raises
    # there, and nothing is torn down blindly — the machine the create made stays.
    assert_raises(Fog::Hyperv::Errors::ServiceError) { finish_wait(cr, interfaces) }
    assert_equal 0, cr.client.call_count(:remove_scvmm_vm)
  end

  # ---- gate 1: the VM Network and the cloud scope -------------------------------

  def test_a_vm_network_the_fabric_does_not_name_refuses
    cr = build_scvmm_cr({}, scvmm_vm_networks: [])

    error = assert_raises(ForemanHyperv::OperationRefused) do
      cr.create_vm(create_attrs(vm_network_id: NETWORK_ID))
    end

    assert_includes error.message, 'VM networks'
    assert_equal 0, cr.client.call_count(:new_scvmm_vm)
  end

  # SCVMM 2025 models NO cloud↔VM-network relation (measured: no property, no
  # cmdlet, no relation table), so the gate checks existence only — a cloud-
  # named create with a network rides it and proceeds.
  def test_a_network_under_a_named_cloud_passes_the_membership_free_gate
    cr = build_scvmm_cr(new_scvmm_vm: completed_answer,
                        scvmm_clouds: [{ id: CLOUD_ID, name: 'cloud-1', host_group_ids: [] }])

    cr.create_vm(create_attrs(vm_network_id: NETWORK_ID))

    assert_equal 1, cr.client.call_count(:new_scvmm_vm)
  end

  def test_a_cloud_the_fabric_does_not_name_refuses
    cr = build_scvmm_cr(new_scvmm_vm: completed_answer)

    error = assert_raises(ForemanHyperv::OperationRefused) do
      cr.create_vm(create_attrs({ vm_network_id: NETWORK_ID }, cloud_id: '11111111-2222-3333-4444-555555555555'))
    end

    assert_includes error.message, 'cloud'
    assert_equal 0, cr.client.call_count(:new_scvmm_vm)
  end

  # ---- gate 2: the VM Subnet membership ------------------------------------------

  def test_a_subnet_of_another_network_refuses
    cr = build_scvmm_cr({}, scvmm_vm_subnets: [{ id: SUBNET_ID, name: 'subnet-1',
                                                 vm_network_id: OTHER_NETWORK_ID, subnet_vlans: [] }])

    error = assert_raises(ForemanHyperv::OperationRefused) do
      cr.create_vm(create_attrs(vm_network_id: NETWORK_ID, vm_subnet_id: SUBNET_ID))
    end

    assert_includes error.message, 'different VM network'
    assert_equal 0, cr.client.call_count(:new_scvmm_vm)
  end

  def test_a_software_defined_network_requires_a_subnet
    cr = build_scvmm_cr({}, scvmm_vm_networks: [{ id: NETWORK_ID, name: 'sdn-net',
                                                  isolation_type: 'WindowsNetworkVirtualization' }])

    assert_raises(ForemanHyperv::OperationRefused) { cr.create_vm(create_attrs(vm_network_id: NETWORK_ID)) }
    assert_equal 0, cr.client.call_count(:new_scvmm_vm)
  end

  def test_a_vlan_network_carrying_two_subnets_requires_one
    cr = build_scvmm_cr({},
                        scvmm_vm_networks: [{ id: NETWORK_ID, name: 'vlan-net', isolation_type: 'VLANNetwork' }],
                        scvmm_vm_subnets: [
                          { id: SUBNET_ID, name: 'subnet-1', vm_network_id: NETWORK_ID, subnet_vlans: [100] },
                          { id: OTHER_SUBNET_ID, name: 'subnet-2', vm_network_id: NETWORK_ID, subnet_vlans: [200] }
                        ])

    assert_raises(ForemanHyperv::OperationRefused) { cr.create_vm(create_attrs(vm_network_id: NETWORK_ID)) }
    assert_equal 0, cr.client.call_count(:new_scvmm_vm)
  end

  # ---- gate 3: the logical switch and its port classification -------------------

  def test_a_logical_switch_the_fabric_does_not_name_refuses
    cr = build_scvmm_cr({}, scvmm_logical_switches: [])

    assert_raises(ForemanHyperv::OperationRefused) { cr.create_vm(create_attrs(logical_switch_id: SWITCH_ID)) }
    assert_equal 0, cr.client.call_count(:new_scvmm_vm)
  end

  # The fabric never answers which hosts a switch reaches or which port
  # classifications are attached to it, so neither may refuse a create.
  def test_a_switch_with_a_named_host_and_a_port_classification_creates
    cr = build_scvmm_cr(
      { new_scvmm_vm: completed_answer },
      scvmm_clouds: [{ id: CLOUD_ID, name: 'cloud-1', host_group_ids: ['grp-1'] }],
      scvmm_hosts: [{ id: 'host-id-1', name: 'node1', host_group_id: 'grp-1' }],
      scvmm_port_classifications: [{ id: OTHER_PORT_CLASS_ID, name: 'pc-other' }]
    )

    handoff_interfaces(cr, create_attrs({ vm_network_id: NETWORK_ID, logical_switch_id: SWITCH_ID,
                                          port_classification_id: OTHER_PORT_CLASS_ID }, vm_host: 'node1'))

    adapter = cr.client.last_kwargs(:new_scvmm_vm)[:network_adapters].first
    assert_equal SWITCH_ID, adapter[:logical_switch]
    assert_equal OTHER_PORT_CLASS_ID, adapter[:port_classification]
  end

  # ---- gate 4: isolation-aware VLAN ----------------------------------------------

  def test_a_manual_vlan_on_a_software_defined_network_refuses
    cr = build_scvmm_cr({},
                        scvmm_vm_networks: [{ id: NETWORK_ID, name: 'sdn-net',
                                              isolation_type: 'WindowsNetworkVirtualization' }],
                        scvmm_vm_subnets: [{ id: SUBNET_ID, name: 'subnet-1',
                                             vm_network_id: NETWORK_ID, subnet_vlans: [] }])

    error = assert_raises(ForemanHyperv::OperationRefused) do
      cr.create_vm(create_attrs(vm_network_id: NETWORK_ID, vm_subnet_id: SUBNET_ID, vlan_id: 100))
    end

    assert_includes error.message, 'manual 802.1Q'
    assert_equal 0, cr.client.call_count(:new_scvmm_vm)
  end

  def test_a_manual_vlan_conflicting_with_the_subnet_refuses
    cr = build_scvmm_cr({},
                        scvmm_vm_networks: [{ id: NETWORK_ID, name: 'vlan-net', isolation_type: 'VLANNetwork' }])

    error = assert_raises(ForemanHyperv::OperationRefused) do
      cr.create_vm(create_attrs(vm_network_id: NETWORK_ID, vm_subnet_id: SUBNET_ID, vlan_id: 200))
    end

    assert_includes error.message, 'not the one'
    assert_equal 0, cr.client.call_count(:new_scvmm_vm)
  end

  def test_a_vlan_network_takes_its_vlan_from_the_subnet
    cr = build_scvmm_cr(new_scvmm_vm: completed_answer,
                        scvmm_vm_networks: [{ id: NETWORK_ID, name: 'vlan-net', isolation_type: 'VLANNetwork' }])

    server = cr.create_vm(create_attrs(vm_network_id: NETWORK_ID, vm_subnet_id: SUBNET_ID, vlan_id: 100))

    assert_equal VM_GUID, server.id
    assert_equal 1, cr.client.call_count(:new_scvmm_vm)
  end

  def test_a_vlan_flag_sent_as_text_is_read_as_a_flag
    %w[NoIsolation VLANNetwork WindowsNetworkVirtualization].each do |isolation|
      network = { id: NETWORK_ID, name: 'net', isolation_type: isolation }
      cr = build_scvmm_cr({}, scvmm_vm_networks: [network])
      gates = ForemanHyperv::ScvmmNicGates.new(cr)
      [false, 'false', '0', ''].each do |flag|
        assert_nil gates.send(:gate_vlan, { vlan_enabled: flag }, network, nil), "#{isolation} #{flag.inspect}"
      end
      assert_raises(ForemanHyperv::OperationRefused, isolation) do
        gates.send(:gate_vlan, { vlan_enabled: 'true' }, network, nil)
      end
    end
  end

  def test_a_vlan_id_must_be_a_whole_number
    cr = build_scvmm_cr
    gates = ForemanHyperv::ScvmmNicGates.new(cr)
    %w[NoIsolation VLANNetwork].product(%w[10.5 10x -10]).each do |isolation, value|
      error = assert_raises(ForemanHyperv::OperationRefused, "#{isolation} #{value}") do
        gates.send(:gate_vlan, { vlan_id: value }, { isolation_type: isolation }, { subnet_vlans: [10] })
      end
      assert_includes error.message, '4094'
    end
  end

  def test_a_manual_vlan_outside_the_range_refuses
    cr = build_scvmm_cr

    error = assert_raises(ForemanHyperv::OperationRefused) do
      cr.create_vm(create_attrs(vm_network_id: NETWORK_ID, vlan_id: 9999))
    end

    assert_includes error.message, 'between 1 and 4094'
    assert_equal 0, cr.client.call_count(:new_scvmm_vm)
  end

  # ---- gate 5: MAC allocation -----------------------------------------------------

  def test_an_explicit_mac_and_a_pool_together_refuse
    cr = build_scvmm_cr

    error = assert_raises(ForemanHyperv::OperationRefused) do
      cr.create_vm(create_attrs(mac_address: EXPLICIT_MAC, mac_address_pool_id: MAC_POOL_ID))
    end

    assert_includes error.message, 'one or the other'
    assert_equal 0, cr.client.call_count(:new_scvmm_vm)
  end

  def test_an_exhausted_mac_pool_refuses_before_the_wire
    cr = build_scvmm_cr({}, scvmm_mac_pools: [{ id: MAC_POOL_ID, name: 'mac-pool-1', available_addresses: 0 }])

    error = assert_raises(ForemanHyperv::OperationRefused) do
      cr.create_vm(create_attrs(mac_address_pool_id: MAC_POOL_ID))
    end

    assert_includes error.message, 'no addresses left'
    assert_equal 0, cr.client.call_count(:new_scvmm_vm)
  end

  # ---- gate 6: the Static IP pools ------------------------------------------------

  def test_an_exhausted_ip_pool_refuses_before_the_wire
    cr = build_scvmm_cr({}, scvmm_ip_pools: [{ id: IP_POOL_ID, name: 'ip-pool-1', vm_subnet_id: SUBNET_ID,
                                               available_addresses: 0, is_ipv6: false }])

    error = assert_raises(ForemanHyperv::OperationRefused) do
      cr.create_vm(create_attrs(vm_subnet_id: SUBNET_ID, ipv4_address_pool_id: IP_POOL_ID))
    end

    assert_includes error.message, 'no addresses left'
    assert_equal 0, cr.client.call_count(:new_scvmm_vm)
  end

  def test_an_ip_pool_of_another_subnet_refuses
    cr = build_scvmm_cr({}, scvmm_ip_pools: [{ id: IP_POOL_ID, name: 'ip-pool-1', vm_subnet_id: OTHER_SUBNET_ID,
                                               available_addresses: 10, is_ipv6: false }])

    assert_raises(ForemanHyperv::OperationRefused) do
      cr.create_vm(create_attrs(vm_subnet_id: SUBNET_ID, ipv4_address_pool_id: IP_POOL_ID))
    end
    assert_equal 0, cr.client.call_count(:new_scvmm_vm)
  end

  def test_an_ipv6_key_on_an_ipv4_pool_refuses
    cr = build_scvmm_cr

    assert_raises(ForemanHyperv::OperationRefused) do
      cr.create_vm(create_attrs(vm_subnet_id: SUBNET_ID, ipv6_address_pool_id: IP_POOL_ID))
    end
    assert_equal 0, cr.client.call_count(:new_scvmm_vm)
  end

  # ---- the create's happy path: children compose, grants couple ------------------

  def test_the_create_composes_the_nic_child_and_rides_one_shell
    cr = build_scvmm_cr(new_scvmm_vm: completed_answer)

    cr.create_vm(create_attrs(vm_network_id: NETWORK_ID, vm_subnet_id: SUBNET_ID))

    intent = cr.client.last_kwargs(:new_scvmm_vm)
    assert_equal [{ vm_network: NETWORK_ID, vm_subnet: SUBNET_ID, mac_address_pool: MAC_POOL_ID }],
                 intent[:network_adapters]
    assert_equal 1, cr.client.call_count(:new_scvmm_vm)
  end

  def test_a_network_less_nic_child_is_skipped_not_composed
    cr = build_scvmm_cr(new_scvmm_vm: completed_answer)

    # Foreman's default NIC for a template clone carries no VM-network source.
    # A bare New-SCVirtualNetworkAdapter NullReferenceExceptions on the server,
    # so the child is SKIPPED (the template carries its own hardware), not sent.
    cr.create_vm(create_attrs)

    intent = cr.client.last_kwargs(:new_scvmm_vm)
    assert_equal [], intent[:network_adapters], 'a network-less NIC must not compose a child'
    assert_equal 1, cr.client.call_count(:new_scvmm_vm)
  end

  # The static MAC rides the composed child: an explicit address first, else
  # Foreman's registered MAC when no pool answers — fog composes
  # -MACAddress/-MACAddressType Static from it, and a named pool rides for
  # the picker.
  def test_an_explicit_mac_rides_the_child
    cr = build_scvmm_cr(new_scvmm_vm: completed_answer)

    handoff_interfaces(cr, create_attrs(vm_network_id: NETWORK_ID, mac_address: '00-16-D3-CC-00-2B'))

    intent = cr.client.last_kwargs(:new_scvmm_vm)
    assert_equal [{ vm_network: NETWORK_ID, mac_address: '00-16-D3-CC-00-2B' }], intent[:network_adapters]
  end

  def test_a_registered_mac_rides_the_child_when_no_pool_answers
    cr = build_scvmm_cr(new_scvmm_vm: completed_answer)

    handoff_interfaces(cr, create_attrs(vm_network_id: NETWORK_ID, registered_mac: '00:16:d3:cc:00:1b'))

    intent = cr.client.last_kwargs(:new_scvmm_vm)
    assert_equal [{ vm_network: NETWORK_ID, mac_address: '00:16:d3:cc:00:1b' }], intent[:network_adapters]
  end

  def test_a_named_pool_rides_the_child_for_the_picker
    cr = build_scvmm_cr(new_scvmm_vm: completed_answer)

    handoff_interfaces(cr, create_attrs(vm_network_id: NETWORK_ID, mac_address_pool_id: MAC_POOL_ID))

    intent = cr.client.last_kwargs(:new_scvmm_vm)
    assert_equal [{ vm_network: NETWORK_ID, mac_address_pool: MAC_POOL_ID }], intent[:network_adapters]
  end

  # A registered MAC beside a named pool rides no MAC key: the pool's pick IS
  # the answer (and the post-create grant registers it) — the registered
  # address never competes with it.
  def test_a_registered_mac_beside_a_pool_rides_no_mac_key
    cr = build_scvmm_cr(new_scvmm_vm: completed_answer)

    handoff_interfaces(cr, create_attrs(vm_network_id: NETWORK_ID, mac_address_pool_id: MAC_POOL_ID,
                                        registered_mac: '00:16:d3:cc:00:1b'))

    intent = cr.client.last_kwargs(:new_scvmm_vm)
    assert_equal [{ vm_network: NETWORK_ID, mac_address_pool: MAC_POOL_ID }], intent[:network_adapters]
  end

  def test_a_macless_create_picks_the_host_group_mac_pool_and_skips_vmware_pools
    fabric = {
      scvmm_hosts: [{ id: 'h-1', name: 'node1.example.com', host_group_id: 'hg-child' }],
      scvmm_host_groups: [{ id: 'hg-root', name: 'All Hosts', path: 'All Hosts' },
                          { id: 'hg-child', name: 'HVCL01', path: 'All Hosts\\HVCL01' }],
      scvmm_mac_pools: [
        { id: 'pool-vmw', name: 'Default VMware MAC address pool', available_addresses: 4_194_304,
          host_group_ids: ['hg-root'] },
        { id: 'pool-root', name: 'Default MAC address pool', available_addresses: 3_998_720,
          host_group_ids: ['hg-root'] },
        { id: 'pool-child', name: 'HVCL01-MAC', available_addresses: 65_536, host_group_ids: ['hg-child'] }
      ]
    }
    cr = build_scvmm_cr({ new_scvmm_vm: completed_answer }, fabric)

    attrs = create_attrs(vm_network_id: NETWORK_ID).merge(vm_host: 'node1.example.com', cloud_id: nil)
    interfaces = handoff_interfaces(cr, attrs)

    assert_equal [{ vm_network: NETWORK_ID, mac_address_pool: 'pool-child' }],
                 cr.client.last_kwargs(:new_scvmm_vm)[:network_adapters]
    assert_equal 'pool-child', interfaces.first[:mac_address_pool_id]
  end

  def test_a_macless_create_falls_back_to_ancestor_non_vmware_pool_and_skips_exhausted_pools
    fabric = {
      scvmm_hosts: [{ id: 'h-1', name: 'node1.example.com', host_group_id: 'hg-child' }],
      scvmm_host_groups: [{ id: 'hg-root', name: 'All Hosts', path: 'All Hosts' },
                          { id: 'hg-child', name: 'HVCL01', path: 'All Hosts\\HVCL01' }],
      scvmm_mac_pools: [
        { id: 'pool-child', name: 'HVCL01-MAC', available_addresses: 0, host_group_ids: ['hg-child'] },
        { id: 'pool-vmw', name: 'Default VMware MAC address pool', available_addresses: 4_194_304,
          host_group_ids: ['hg-root'] },
        { id: 'pool-root', name: 'Default MAC address pool', available_addresses: 3_998_720,
          host_group_ids: ['hg-root'] }
      ]
    }
    cr = build_scvmm_cr({ new_scvmm_vm: completed_answer }, fabric)

    cr.create_vm(create_attrs(vm_network_id: NETWORK_ID).merge(vm_host: 'node1.example.com', cloud_id: nil))

    assert_equal [{ vm_network: NETWORK_ID, mac_address_pool: 'pool-root' }],
                 cr.client.last_kwargs(:new_scvmm_vm)[:network_adapters]
  end

  def test_a_macless_create_leaves_the_adapter_unpooled_when_no_pool_is_available
    cr = build_scvmm_cr({ new_scvmm_vm: completed_answer }, scvmm_mac_pools: [])

    cr.create_vm(create_attrs(vm_network_id: NETWORK_ID))

    assert_equal [{ vm_network: NETWORK_ID }], cr.client.last_kwargs(:new_scvmm_vm)[:network_adapters]
  end

  # The MACs Foreman knows reach the picker normalized, only when a pool is
  # asked to pick, and only those inside that pool's own range.
  def known_macs_sent(nic, pool = {})
    cr = build_scvmm_cr({ new_scvmm_vm: completed_answer },
                        scvmm_mac_pools: [{ id: MAC_POOL_ID, name: 'mac-pool-1',
                                            available_addresses: 100 }.merge(pool)])
    relation = stub('nic-relation')
    relation.stubs(:not).returns(relation)
    relation.stubs(:pluck).returns(['00:16:d3:cc:00:1a', '00:16:d3:dd:00:1a', 'garbage', nil])
    Nic::Base.stubs(:where).returns(relation)
    handoff_interfaces(cr, create_attrs({ vm_network_id: NETWORK_ID }.merge(nic)))
    cr.client.last_kwargs(:new_scvmm_vm)[:avoid_macs]
  end

  def test_a_pool_create_avoids_the_macs_foreman_knows
    assert_equal ['00:16:d3:cc:00:1a', '00:16:d3:dd:00:1a'], known_macs_sent({ mac_address_pool_id: MAC_POOL_ID }),
                 'a pool with no known range keeps every MAC'
  end

  def test_a_create_without_a_pool_sends_no_macs
    assert_empty known_macs_sent({ mac_address: EXPLICIT_MAC })
  end

  def test_macs_outside_the_pool_range_are_not_sent
    range = { mac_address_range_start: '00:16:D3:CC:00:00', mac_address_range_end: '00:16:D3:CC:FF:FF' }

    assert_equal ['00:16:d3:cc:00:1a'], known_macs_sent({ mac_address_pool_id: MAC_POOL_ID }, range)
  end

  def test_the_handoff_carries_host_group_default_pool_and_all_pool_avoidance
    fabric = {
      scvmm_host_groups: [{ id: GROUP_ID, name: 'Lab', path: 'Lab' }],
      scvmm_hosts: [{ id: 'h-1', name: 'node1', host_group_id: GROUP_ID }],
      scvmm_vm_templates: [{ id: TEMPLATE_ID }],
      scvmm_mac_pools: [
        { id: MAC_POOL_ID, name: 'default-pool', available_addresses: 100, host_group_ids: [GROUP_ID],
          mac_address_range_start: '00:16:D3:CC:00:00', mac_address_range_end: '00:16:D3:CC:FF:FF' },
        { id: MAC_POOL_2_ID, name: 'row-pool', available_addresses: 100,
          mac_address_range_start: '00:16:D3:DD:00:00', mac_address_range_end: '00:16:D3:DD:FF:FF' }
      ]
    }
    chosen = { index: 0, mac_address: '0016D3DD001A', mac_address_pool_id: MAC_POOL_2_ID }
    cr = build_scvmm_cr({ new_scvmm_vm: completed_answer.merge(chosen_macs: [chosen]) }, fabric)
    relation = stub('nic-relation')
    relation.stubs(:not).returns(relation)
    relation.stubs(:pluck).returns(['00:16:d3:cc:00:1a', '00:16:d3:dd:00:1a', '00:16:d3:ee:00:1a'])
    Nic::Base.stubs(:where).returns(relation)
    input = nil
    ForemanTasks.expects(:async_task).with do |klass, wait_input|
      input = wait_input
      klass == ForemanHyperv::ScvmmJobWait
    end

    cr.create_vm(create_attrs({ vm_network_id: NETWORK_ID, mac_address_pool_id: MAC_POOL_2_ID },
                              vm_template_id: TEMPLATE_ID, cloud_id: nil,
                              host_group_id: GROUP_ID, vm_host: 'node1'))

    expected = ['00:16:d3:cc:00:1a', '00:16:d3:dd:00:1a']
    assert_equal expected, cr.client.last_kwargs(:new_scvmm_vm)[:avoid_macs]
    assert_equal GROUP_ID, input[:post_create_payload][:host_group]
    assert_equal MAC_POOL_ID, input[:post_create_payload][:default_mac_pool]
    assert_equal expected, input[:post_create_payload][:avoid_macs]
    assert_equal chosen[:mac_address], input[:interfaces].first[:chosen_mac]
  end

  # The create's own MAC answers pin the wire row that composed each child:
  # the answer's index counts children, and the host-side write-back lands
  # the MACs on Foreman's NICs from the pinned positions.
  def test_the_create_pins_the_chosen_macs_to_their_wire_rows
    answer = completed_answer.merge(
      chosen_macs: [{ index: 0, mac_address: '0016D3CC001A', mac_address_pool_id: nil }]
    )
    cr = build_scvmm_cr(new_scvmm_vm: answer)

    server = cr.create_vm(create_attrs(vm_network_id: NETWORK_ID, mac_address: '00-16-D3-CC-00-2B'))

    assert_equal [{ index: 0, mac_address: '0016D3CC001A', mac_address_pool_id: nil, nic_position: 0 }],
                 server.scvmm_planned_macs
  end

  # Every SCVMM adapter is static: a Dynamic type ask refuses before any wire.
  def test_a_dynamic_mac_type_refuses_before_any_wire
    cr = build_scvmm_cr

    error = assert_raises(ForemanHyperv::OperationRefused) do
      cr.create_vm(create_attrs(mac_address_type: 'Dynamic', vm_network_id: NETWORK_ID))
    end

    assert_includes error.message, 'Dynamic MAC addresses are not supported'
    assert_equal 0, cr.client.call_count(:new_scvmm_vm)
  end

  def test_a_dynamic_mac_type_refuses_on_the_edit_too
    cr = saved_cr(get_scvmm_vm_display_summary: { network_adapters: [] })

    error = assert_raises(ForemanHyperv::OperationRefused) do
      cr.save_vm(VM_GUID, interfaces_attributes: { '0' => { identity: ADAPTER_ID,
                                                            mac_address_type: 'Dynamic' } })
    end

    assert_includes error.message, 'Dynamic MAC addresses are not supported'
    assert_equal 0, cr.client.call_count(:edit_scvmm_vm_devices)
  end

  # The create's pool grant rides the finisher's ONE call: the payload's
  # adapter row names the pool, and a picker's pick carries no ask — the
  # finisher verifies the live adapter's address against it.
  def test_the_mac_pool_rides_the_finish_payload
    cr = build_scvmm_cr(new_scvmm_vm: completed_answer, **finisher_answers)
    interfaces = handoff_interfaces(cr, create_attrs(vm_network_id: NETWORK_ID,
                                                     mac_address_pool_id: MAC_POOL_ID))
    stub_uncommitted_host(cr)

    finish_wait(cr, interfaces)

    entry = cr.client.last_kwargs(:finish_scvmm_vm)[:network_adapters].first
    assert_equal MAC_POOL_ID, entry[:mac_address_pool]
    assert_nil entry[:mac_address], 'a picker\'s pick verifies from the live adapter — no ask rides'
    assert_equal 0, cr.client.call_count(:edit_scvmm_vm_devices), 'the grant is the finisher\'s idempotent step'
  end

  def test_an_explicit_static_mac_rides_the_finish_payload
    cr = build_scvmm_cr(new_scvmm_vm: completed_answer, **finisher_answers)
    interfaces = handoff_interfaces(cr, create_attrs(vm_network_id: NETWORK_ID, mac_address: EXPLICIT_MAC))
    stub_uncommitted_host(cr)

    finish_wait(cr, interfaces)

    entry = cr.client.last_kwargs(:finish_scvmm_vm)[:network_adapters].first
    assert_equal EXPLICIT_MAC, entry[:mac_address]
  end

  def test_the_ip_payload_row_carries_foreman_address_first
    cr = build_scvmm_cr(new_scvmm_vm: completed_answer, **finisher_answers)
    interfaces = handoff_interfaces(cr,
                                    create_attrs(vm_network_id: NETWORK_ID, vm_subnet_id: SUBNET_ID,
                                                 ipv4_address_pool_id: IP_POOL_ID, ip: '192.0.2.10'))
    stub_uncommitted_host(cr)

    finish_wait(cr, interfaces)

    entry = cr.client.last_kwargs(:finish_scvmm_vm)[:network_adapters].first
    assert_equal IP_POOL_ID, entry[:ipv4_address_pool]
    assert_equal '192.0.2.10', entry[:ip_address], 'the row\'s Foreman address rides the payload first'
  end

  # The row's own answers ride the compute-attributes merge — the
  # fabric intent merges, the Foreman addresses and the registered MAC do not
  # drop with it, and the registered MAC never trips Gate 5's mutual exclusion
  # (it is carried strictly as :registered_mac, never :mac). Beside a named
  # pool the registered MAC rides no ask — the picker's pick is the answer.
  def test_the_compute_attributes_shape_keeps_the_row_answers_and_the_registered_mac
    cr = build_scvmm_cr(new_scvmm_vm: completed_answer, **finisher_answers)
    nic = { compute_attributes: { mac_address_pool_id: MAC_POOL_ID, vm_network_id: NETWORK_ID,
                                  vm_subnet_id: SUBNET_ID, ipv4_address_pool_id: IP_POOL_ID },
            ip: '192.0.2.11', ip6: '2001:db8::11', registered_mac: '00-16-D3-CC-00-1B' }
    interfaces = handoff_interfaces(cr, create_attrs(nic))
    stub_uncommitted_host(cr)

    finish_wait(cr, interfaces)

    entry = cr.client.last_kwargs(:finish_scvmm_vm)[:network_adapters].first
    assert_equal MAC_POOL_ID, entry[:mac_address_pool], 'the pool grant rides the merge'
    assert_nil entry[:mac_address], 'a registered MAC beside a pool rides no ask'
    assert_equal IP_POOL_ID, entry[:ipv4_address_pool]
    assert_equal '192.0.2.11', entry[:ip_address], 'the row\'s Foreman address rides the payload'
  end

  # The finisher's own account of a failed step: the refusal names it, the
  # marker says 'failed' so a waiting pull stops, and no power-on rides.
  def test_an_incomplete_finish_names_the_failed_step_and_marks_it
    cr = build_scvmm_cr(new_scvmm_vm: completed_answer,
                        **finisher_answers,
                        finish_scvmm_vm: { vm: { id: VM_GUID },
                                           network_adapters: [],
                                           steps: [{ name: 'grant_pool_records', target: 'pool-1',
                                                     result: 'failed', message: 'the pool refused' }],
                                           completed: false })
    interfaces = handoff_interfaces(cr, create_attrs(vm_network_id: NETWORK_ID,
                                                     mac_address_pool_id: MAC_POOL_ID))
    stub_uncommitted_host(cr)

    error = assert_raises(Foreman::Exception) { finish_wait(cr, interfaces) }

    assert_includes error.message, 'grant_pool_records'
    assert_includes error.message, 'the pool refused'
    marker = cr.scvmm_job_completion.read_ready(SCVMM_ID)
    assert_equal 'failed', marker['state']
    assert_equal 0, cr.client.call_count(:start_scvmm_vm), 'no power-on for an unfinished machine'
  end

  # ---- gate 7: the save path's add/update/remove with revocation ------------------

  def saved_cr(answers = {})
    build_scvmm_cr({ get_scvmm_vm: { VM_GUID => { id: VM_GUID, scvmm_id: SCVMM_ID, name: 'vm-1' } } }.merge(answers))
  end

  # The one adapter row of the one device call.
  def device_row(cr, action)
    assert_equal 1, cr.client.call_count(:edit_scvmm_vm_devices), 'an edit makes one device call'
    rows = cr.client.last_kwargs(:edit_scvmm_vm_devices)[:network_adapters]
    assert_equal [action], rows.pluck(:action)
    rows.first
  end

  def test_a_removed_nic_revokes_its_granted_addresses_first
    cr = saved_cr(get_scvmm_vm_display_summary: { network_adapters: [{ id: ADAPTER_ID,
                                                                       ipv4_address_pool_id: IP_POOL_ID,
                                                                       ipv4_addresses: ['192.0.2.10'] }] })

    cr.save_vm(VM_GUID, interfaces_attributes: { '0' => { identity: ADAPTER_ID, _destroy: '1' } })

    row = device_row(cr, 'remove')
    assert_equal ADAPTER_ID, row[:network_adapter_id]
    assert_equal ['192.0.2.10'], row[:revoke_ip_addresses]
  end

  def test_every_removal_flag_of_an_api_row_removes_the_adapter
    [{ _destroy: true }, { _destroy: 'true' }, { _destroy: 1 }, { _destroy: '1' }, { _delete: true }].each do |flag|
      cr = saved_cr(get_scvmm_vm_display_summary: { network_adapters: [{ id: ADAPTER_ID }] })

      cr.save_vm(VM_GUID, interfaces_attributes: { '0' => { identity: ADAPTER_ID, **flag } })

      assert_equal ADAPTER_ID, device_row(cr, 'remove')[:network_adapter_id], flag.inspect
    end
  end

  def test_the_removal_of_an_adapter_that_is_gone_changes_nothing
    cr = saved_cr(get_scvmm_vm_display_summary: { network_adapters: [] })

    cr.save_vm(VM_GUID, interfaces_attributes: { '0' => { identity: ADAPTER_ID, _destroy: '1' } })

    assert_equal 0, cr.client.call_count(:edit_scvmm_vm_devices)
  end

  def test_every_call_of_an_adapter_edit_names_both_machine_ids
    row = { id: ADAPTER_ID, ipv4_address_pool_id: IP_POOL_ID, ipv4_addresses: ['192.0.2.10'] }
    cr = saved_cr(get_scvmm_vm_display_summary: { network_adapters: [row] })

    cr.save_vm(VM_GUID, interfaces_attributes: { '0' => { identity: ADAPTER_ID, _destroy: '1' },
                                                 '1' => { vm_network_id: NETWORK_ID, mac_address: EXPLICIT_MAC } })

    calls = cr.client.calls.select { |request, _kwargs| request.to_s.match?(/devices|display_summary/) }
    assert_equal %i[get_scvmm_vm_display_summary edit_scvmm_vm_devices], calls.map(&:first)
    calls.each do |request, kwargs|
      assert_equal [VM_GUID, SCVMM_ID], kwargs.values_at(:id, :scvmm_id), "#{request} must pass both ids"
    end
  end

  def test_an_updated_nic_re_gates_and_re_pools_with_revocation
    cr = build_scvmm_cr(
      { get_scvmm_vm: { VM_GUID => { id: VM_GUID, scvmm_id: SCVMM_ID, name: 'vm-1' } },
        get_scvmm_vm_display_summary: { network_adapters: [{ id: ADAPTER_ID,
                                                             ipv4_address_pool_id: IP_POOL_ID,
                                                             ipv4_addresses: ['192.0.2.10'] }] } },
      scvmm_ip_pools: [{ id: IP_POOL_2_ID, name: 'ip-pool-2', vm_subnet_id: SUBNET_ID,
                         available_addresses: 5, is_ipv6: false }]
    )

    cr.save_vm(VM_GUID, interfaces_attributes: { '0' => { identity: ADAPTER_ID, vm_subnet_id: SUBNET_ID,
                                                          ipv4_address_pool_id: IP_POOL_2_ID } })

    row = device_row(cr, 'set')
    assert_equal ['192.0.2.10'], row[:revoke_ip_addresses]
    assert_equal SUBNET_ID, row[:vm_subnet]
    assert_equal IP_POOL_2_ID, row[:ipv4_address_pool]
  end

  # The form's empty VLAN vocabulary is the gate's own "no VLAN intent": an
  # empty field never reaches the wire as a value — and an edit that carries
  # nothing else composes no Set- at all (the grant-only edit never does).
  def test_an_empty_manual_vlan_from_the_form_never_reaches_the_wire
    cr = saved_cr(get_scvmm_vm_display_summary: { network_adapters: [{ id: ADAPTER_ID }] })

    cr.save_vm(VM_GUID, interfaces_attributes: { '0' => { identity: ADAPTER_ID, vlan_id: '',
                                                          vlan_enabled: '' } })

    assert_equal 0, cr.client.call_count(:edit_scvmm_vm_devices),
                 'an edit that carries no change composes no empty Set-'
  end

  # The import stores the 0 that SCVMM reports, and the edit form sends it back.
  def test_the_zero_vlan_of_an_untagged_adapter_is_no_vlan
    row = { id: ADAPTER_ID, vm_network_id: NETWORK_ID, vlan_enabled: false, vlan_id: 0 }
    ask = { 'identity' => ADAPTER_ID, 'vm_network_id' => NETWORK_ID, 'vlan_id' => '0' }
    cr = saved_cr(get_scvmm_vm_display_summary: { network_adapters: [row] })
    cr.save_vm(VM_GUID, 'interfaces_attributes' => { '0' => { 'id' => '5', 'compute_attributes' => ask } })

    assert_equal 0, cr.client.call_count(:edit_scvmm_vm_devices), 'an unchanged untagged adapter writes nothing'

    tagged = saved_cr(get_scvmm_vm_display_summary: { network_adapters: [row.merge(vlan_enabled: true, vlan_id: 7)] })
    tagged.save_vm(VM_GUID, 'interfaces_attributes' => { '0' => { 'id' => '5', 'compute_attributes' => ask } })

    assert_equal false, device_row(tagged, 'set')[:vlans_enabled], 'a 0 on a tagged adapter removes the VLAN'
  end

  def test_a_create_sends_the_vlan_id_unless_the_flag_turns_the_vlan_off
    expected = { nil => '100', '' => '100', true => '100', '1' => '100', false => nil, '0' => nil, 'false' => nil }
    expected.each do |flag, sent|
      cr = build_scvmm_cr(new_scvmm_vm: completed_answer)

      handoff_interfaces(cr, create_attrs(vm_network_id: NETWORK_ID, registered_mac: EXPLICIT_MAC,
                                          vlan_enabled: flag, vlan_id: '100'))

      adapter = cr.client.last_kwargs(:new_scvmm_vm)[:network_adapters].first
      assert_equal [sent, NETWORK_ID], adapter.values_at(:vlan_id, :vm_network), "vlan_enabled: #{flag.inspect}"
    end
  end

  def test_the_finished_adapters_are_matched_to_the_host_interfaces_in_order
    kept = { 'vm_network_id' => NETWORK_ID }
    interfaces = Array.new(2) { stub(physical?: true, mac: nil, compute_attributes: kept.merge('mac_address' => 'x')) }
    interfaces.each_with_index do |nic, index|
      nic.expects(:compute_attributes=).with(kept.merge('identity' => "adapter-#{index}"))
      nic.expects(:mac=).with("00:16:d3:cc:00:1#{index}")
      nic.expects(:save!)
    end
    host = stub(interfaces: [interfaces.first, stub(physical?: false), interfaces.last])
    adapters = Array.new(3) { |index| { id: "adapter-#{index}", mac_address: "0016D3CC001#{index}" } }

    build_scvmm_cr.send(:scvmm_nics).reconcile(host, network_adapters: adapters)
  end

  # The template's adapter is listed first. Interfaces with a MAC find theirs, the other gets what is left.
  def test_the_finished_adapters_are_matched_by_mac_before_the_order
    macs = { '00:16:d3:cc:00:11' => 'requested-1', nil => 'template', '00:16:D3:CC:00:12' => 'requested-2' }
    interfaces = macs.map do |mac, identity|
      nic = stub(physical?: true, mac: mac, compute_attributes: nil)
      nic.expects(:compute_attributes=).with({ 'identity' => identity })
      nic.expects(:mac=).with(mac ? mac.downcase : '00:16:d3:cc:00:99')
      nic.expects(:save!)
      nic
    end
    adapters = [{ id: 'template', mac_address: '0016D3CC0099' }, { id: 'requested-2', mac_address: '0016D3CC0012' },
                { id: 'requested-1', mac_address: '0016D3CC0011' }]

    build_scvmm_cr.send(:scvmm_nics).reconcile(stub(interfaces: interfaces), network_adapters: adapters)
  end

  # What the finisher gets for a machine whose template or hardware profile may bring an adapter.
  def finish_kwargs_for(overrides, fabric = {}, create_answer: {})
    Rails.cache.clear
    chosen = { index: 0, mac_address: EXPLICIT_MAC, mac_address_pool_id: MAC_POOL_ID }
    answer = completed_answer.merge(chosen_macs: [chosen]).merge(create_answer)
    cr = build_scvmm_cr({ new_scvmm_vm: answer, **finisher_answers },
                        { scvmm_vm_templates: [{ id: TEMPLATE_ID }], scvmm_hardware_profiles: [{ id: PROFILE_ID }],
                          scvmm_mac_pools: [{ id: MAC_POOL_ID, name: 'mac-pool-1', available_addresses: 100,
                                              mac_address_range_start: '00:16:D3:CC:00:00',
                                              mac_address_range_end: '00:16:D3:CC:FF:FF' }] }.merge(fabric))
    input = nil
    ForemanTasks.stubs(:async_task).with { |_klass, wait_input| input = wait_input }
    cr.create_vm(create_attrs({ vm_network_id: NETWORK_ID, mac_address_pool_id: MAC_POOL_ID }, overrides))
    relation = stub('nic-relation')
    relation.stubs(:not).returns(relation)
    relation.stubs(:pluck).returns(['00:16:d3:cc:00:1a', '00:16:d3:dd:00:1a'])
    Nic::Base.stubs(:where).returns(relation)
    stub_uncommitted_host(cr)
    Rails.cache.delete(cr.scvmm_job_completion.ready_key(SCVMM_ID))
    # The task stores its input as JSON.
    action = ForemanHyperv::ScvmmJobWait.allocate
    action.stubs(input: JSON.parse(input.to_json).with_indifferent_access, compute_resource: cr,
                 external_task: { 'state' => 'ready_to_finish' })
    action.send(:finish_scvmm_wait!)
    cr.client.last_kwargs(:finish_scvmm_vm)
  end

  def test_the_finisher_gets_the_chosen_mac_and_a_pool_for_the_adapters_of_a_template
    [{ vm_template_id: TEMPLATE_ID }, { hardware_profile_id: PROFILE_ID }].each do |source|
      kwargs = finish_kwargs_for(source)

      assert_equal EXPLICIT_MAC, kwargs[:network_adapters].first[:mac_address], source.inspect
      assert_equal MAC_POOL_ID, kwargs[:network_adapters].first[:mac_address_pool]
      assert_equal MAC_POOL_ID, kwargs[:default_mac_pool]
      assert_equal ['00:16:d3:cc:00:1a'], kwargs[:avoid_macs], 'only what Foreman knows inside the pool'
    end
  end

  def test_the_template_create_produces_existing_adapter_ids_end_to_end
    fabric = {
      scvmm_host_groups: [{ id: GROUP_ID, name: 'Lab', path: 'Lab' }],
      scvmm_hosts: [{ id: 'h-1', name: 'node1', host_group_id: GROUP_ID }]
    }

    kwargs = finish_kwargs_for(
      { vm_template_id: TEMPLATE_ID, host_group_id: GROUP_ID, vm_host: 'node1', cloud_id: nil },
      fabric, create_answer: { existing_adapter_ids: [ADAPTER_ID] }
    )

    assert_equal [ADAPTER_ID], kwargs[:existing_adapter_ids],
                 'the create response rides through the real wait without manual injection'
    assert_equal GROUP_ID, kwargs[:host_group]
    assert_equal MAC_POOL_ID, kwargs[:default_mac_pool]
    assert_equal ['00:16:d3:cc:00:1a'], kwargs[:avoid_macs]
  end

  def test_the_finisher_gets_row_pool_avoidance_without_a_default_pool
    kwargs = finish_kwargs_for({})

    assert_equal EXPLICIT_MAC, kwargs[:network_adapters].first[:mac_address]
    assert_not kwargs.key?(:default_mac_pool)
    assert_equal ['00:16:d3:cc:00:1a'], kwargs[:avoid_macs]
  end

  def test_a_template_create_works_without_a_usable_pool
    cr = build_scvmm_cr({ new_scvmm_vm: completed_answer },
                        scvmm_vm_templates: [{ id: TEMPLATE_ID }], scvmm_mac_pools: [])

    assert_nil cr.send(:scvmm_nics).default_mac_pool(vm_template_id: TEMPLATE_ID)
    interfaces = handoff_interfaces(cr, create_attrs({ vm_network_id: NETWORK_ID, mac_address: EXPLICIT_MAC },
                                                     vm_template_id: TEMPLATE_ID))
    assert_equal 1, interfaces.size
  end

  def test_a_filled_manual_vlan_rides_the_edit
    cr = saved_cr(get_scvmm_vm_display_summary: { network_adapters: [{ id: ADAPTER_ID }] })

    cr.save_vm(VM_GUID, interfaces_attributes: { '0' => { identity: ADAPTER_ID,
                                                          vm_network_id: NETWORK_ID,
                                                          vlan_id: '100' } })

    kwargs = device_row(cr, 'set')
    assert_equal '100', kwargs[:vlan_id]
    assert_equal true, kwargs[:vlans_enabled], 'a VLAN id without the flag rides the flag'
  end

  # A named-blank VLAN on an adapter that carries one is a clear ask —
  # it rides vlans_enabled false instead of being stripped by .compact.
  def test_a_blanked_vlan_on_an_adapter_that_carries_one_clears_it
    cr = saved_cr(get_scvmm_vm_display_summary: { network_adapters: [{ id: ADAPTER_ID, vlan_enabled: true,
                                                                       vlan_id: '100' }] })

    cr.save_vm(VM_GUID, interfaces_attributes: { '0' => { identity: ADAPTER_ID, vm_network_id: NETWORK_ID,
                                                          vlan_id: '' } })

    kwargs = device_row(cr, 'set')
    assert_equal false, kwargs[:vlans_enabled]
    assert_not kwargs.key?(:vlan_id)
  end

  def test_a_blank_vlan_on_a_row_naming_no_binding_clears_nothing
    cr = saved_cr(get_scvmm_vm_display_summary: { network_adapters: [{ id: ADAPTER_ID, vlan_enabled: true,
                                                                       vlan_id: '100' }] })

    cr.save_vm(VM_GUID, interfaces_attributes: { '0' => { identity: ADAPTER_ID, vlan_id: '' } })

    assert_equal 0, cr.client.call_count(:edit_scvmm_vm_devices),
                 'a resubmitted blank VLAN is not a clear ask'
  end

  def test_a_blank_ip_pool_on_a_row_naming_no_binding_releases_nothing
    cr = saved_cr(get_scvmm_vm_display_summary: { network_adapters: [{ id: ADAPTER_ID,
                                                                       ipv4_address_pool_id: IP_POOL_ID,
                                                                       ipv4_addresses: ['192.0.2.10'] }] })

    cr.save_vm(VM_GUID, interfaces_attributes: { '0' => { identity: ADAPTER_ID, ipv4_address_pool_id: '' } })

    assert_equal 0, cr.client.call_count(:edit_scvmm_vm_devices),
                 'a resubmitted blank pool is not a release ask'
  end

  def test_blank_subnet_and_port_classification_on_a_bound_adapter_change_nothing
    cr = saved_cr(get_scvmm_vm_display_summary: { network_adapters: [{ id: ADAPTER_ID,
                                                                       vm_network_id: NETWORK_ID,
                                                                       vm_subnet_id: SUBNET_ID,
                                                                       port_classification_id: PORT_CLASS_ID }] })

    cr.save_vm(VM_GUID, interfaces_attributes: { '0' => { identity: ADAPTER_ID, vm_subnet_id: '',
                                                          port_classification_id: '' } })

    assert_equal 0, cr.client.call_count(:edit_scvmm_vm_devices),
                 'blank subnet and port classification are no-asks, not clears'
  end

  # The wire carries no unbind — a blanked VM network refuses instead of
  # being silently ignored.
  def test_a_blanked_vm_network_on_an_bound_adapter_refuses_the_unbind
    cr = saved_cr(get_scvmm_vm_display_summary: { network_adapters: [{ id: ADAPTER_ID,
                                                                       vm_network_id: NETWORK_ID,
                                                                       logical_switch_id: SWITCH_ID }] })

    error = assert_raises(ForemanHyperv::OperationRefused) do
      cr.save_vm(VM_GUID, interfaces_attributes: { '0' => { identity: ADAPTER_ID, vm_network_id: '',
                                                            logical_switch_id: SWITCH_ID } })
    end

    assert_includes error.message, 'cannot be cleared'
    assert_equal 0, cr.client.call_count(:edit_scvmm_vm_devices)
  end

  # An adapter already holding the family on the SAME pool keeps
  # its allocation — a retry never double-allocates. The form re-submits the
  # subnet alongside the pool (the pool gate demands it), so the Set- rides
  # for the subnet alone — a pool never rides a Set- — and neither the
  # revoke nor the grant leg fires.
  def test_an_edit_that_changes_no_pool_re_grants_nothing
    cr = saved_cr(get_scvmm_vm_display_summary: { network_adapters: [{ id: ADAPTER_ID,
                                                                       ipv4_address_pool_id: IP_POOL_ID,
                                                                       ipv4_addresses: ['192.0.2.10'] }] })

    cr.save_vm(VM_GUID, interfaces_attributes: { '0' => { identity: ADAPTER_ID,
                                                          vm_subnet_id: SUBNET_ID,
                                                          ipv4_address_pool_id: IP_POOL_ID } })

    row = device_row(cr, 'set')
    assert_equal SUBNET_ID, row[:vm_subnet]
    assert_empty row[:revoke_ip_addresses]
    assert_not row.key?(:ipv4_address_pool)
  end

  # A repool revokes ONLY the changed family — the untouched family
  # keeps its allocation.
  def test_a_repooled_family_revokes_only_its_own_addresses
    ipv6_pool = '8b9c0d1e-2f3a-4b4c-5d6e-7f8091a2b3c4'
    cr = saved_cr(get_scvmm_vm_display_summary: { network_adapters: [{ id: ADAPTER_ID,
                                                                       ipv4_address_pool_id: IP_POOL_ID,
                                                                       ipv4_addresses: ['192.0.2.10'],
                                                                       ipv6_address_pool_id: ipv6_pool,
                                                                       ipv6_addresses: ['2001:db8::10'] }] })
    cr.stubs(:scvmm_ip_pools).returns(
      [{ id: IP_POOL_ID, name: 'ip-pool-1', vm_subnet_id: SUBNET_ID, available_addresses: 10, is_ipv6: false },
       { id: IP_POOL_2_ID, name: 'ip-pool-2', vm_subnet_id: SUBNET_ID, available_addresses: 5, is_ipv6: false }]
    )

    cr.save_vm(VM_GUID, interfaces_attributes: { '0' => { identity: ADAPTER_ID, vm_subnet_id: SUBNET_ID,
                                                          ipv4_address_pool_id: IP_POOL_2_ID } })

    row = device_row(cr, 'set')
    assert_equal ['192.0.2.10'], row[:revoke_ip_addresses], 'only the changed family is revoked'
    assert_equal IP_POOL_2_ID, row[:ipv4_address_pool]
    assert_not row.key?(:ipv6_address_pool)
  end

  # A MAC grant the row already answers is held, never re-granted: the
  # adapter carries the explicit address, or the pool the edit names already
  # granted it. A retry never double-allocates the pool.
  def test_an_edit_naming_the_mac_the_adapter_already_carries_grants_nothing
    cr = saved_cr(get_scvmm_vm_display_summary: { network_adapters: [{ id: ADAPTER_ID,
                                                                       mac_address: '00-16-D3-CC-00-1A' }] })

    cr.save_vm(VM_GUID, interfaces_attributes: { '0' => { identity: ADAPTER_ID,
                                                          mac_address: EXPLICIT_MAC } })

    assert_equal 0, cr.client.call_count(:edit_scvmm_vm_devices)
  end

  def test_an_edit_naming_the_mac_pool_the_adapter_was_already_granted_from_grants_nothing
    cr = saved_cr(get_scvmm_vm_display_summary: { network_adapters: [{ id: ADAPTER_ID,
                                                                       mac_address_pool_id: MAC_POOL_ID,
                                                                       mac_address: '0016D3CC001A' }] })

    cr.save_vm(VM_GUID, interfaces_attributes: { '0' => { identity: ADAPTER_ID,
                                                          mac_address_pool_id: MAC_POOL_ID } })

    assert_equal 0, cr.client.call_count(:edit_scvmm_vm_devices)
  end

  # The form keeps sending the pool, so the pool must not hide the new address.
  def test_a_mac_changed_in_foreman_wins_over_the_pool_that_gave_the_old_one
    summary = { network_adapters: [{ id: ADAPTER_ID, mac_address_pool_id: MAC_POOL_ID, mac_address: '0016D3CC001A' }] }
    ask = { identity: ADAPTER_ID, mac_address_pool_id: MAC_POOL_ID }
    cr = saved_cr(get_scvmm_vm_display_summary: summary)
    cr.save_vm(VM_GUID, interfaces_attributes: { '0' => ask.merge(registered_mac: '00:16:d3:cc:00:2b') })

    row = device_row(cr, 'set')
    assert_equal '00:16:d3:cc:00:2b', row[:mac_address]
    assert_not row.key?(:mac_address_pool)

    same = saved_cr(get_scvmm_vm_display_summary: summary)
    same.save_vm(VM_GUID, interfaces_attributes: { '0' => ask.merge(registered_mac: '00:16:d3:cc:00:1a') })

    assert_equal 0, same.client.call_count(:edit_scvmm_vm_devices), 'an unchanged address writes nothing'
  end

  def test_the_save_answers_the_mac_addresses_that_were_written
    written = [{ action: 'add', id: ADAPTER_ID, mac_address: '00:16:d3:cc:00:2b', from_pool: true }]
    cr = saved_cr(edit_scvmm_vm_devices: { steps: [], network_adapters: written, completed: true })

    vm = cr.save_vm(VM_GUID, interfaces_attributes: { '1' => { mac_address_pool_id: MAC_POOL_ID } })

    assert_equal written, vm.scvmm_written_adapters
  end

  # An edit naming a DIFFERENT static MAC rides the set verbs' path (the
  # adapter's MAC changes; the running-machine refusal rides a later commit).
  def test_an_edit_naming_a_different_static_mac_sets_it
    cr = saved_cr(get_scvmm_vm_display_summary: { network_adapters: [{ id: ADAPTER_ID,
                                                                       mac_address: '00-16-D3-CC-00-1A' }] })

    cr.save_vm(VM_GUID, interfaces_attributes: { '0' => { identity: ADAPTER_ID,
                                                          mac_address: '00-16-D3-CC-00-2B' } })

    kwargs = device_row(cr, 'set')
    assert_equal '00-16-D3-CC-00-2B', kwargs[:mac_address]
  end

  # Foreman's registered MAC is an ask too — off, it writes static when it
  # differs; the held form never re-writes.
  def test_an_edit_writing_a_registered_mac_while_off_sets_it_static
    cr = saved_cr(get_scvmm_vm: { VM_GUID => { id: VM_GUID, scvmm_id: SCVMM_ID, name: 'vm-1', state: :Off } },
                  get_scvmm_vm_display_summary: { network_adapters: [{ id: ADAPTER_ID,
                                                                       mac_address: '00-16-D3-CC-00-1A' }] })

    cr.save_vm(VM_GUID, interfaces_attributes: { '0' => { identity: ADAPTER_ID,
                                                          registered_mac: '00:16:d3:cc:00:2b' } })

    kwargs = device_row(cr, 'set')
    assert_equal '00:16:d3:cc:00:2b', kwargs[:mac_address]
  end

  def test_an_edit_repeating_the_registered_mac_the_adapter_holds_sets_nothing
    cr = saved_cr(get_scvmm_vm: { VM_GUID => { id: VM_GUID, scvmm_id: SCVMM_ID, name: 'vm-1', state: :Off } },
                  get_scvmm_vm_display_summary: { network_adapters: [{ id: ADAPTER_ID,
                                                                       mac_address: '00-16-D3-CC-00-1A' }] })

    cr.save_vm(VM_GUID, interfaces_attributes: { '0' => { identity: ADAPTER_ID,
                                                          registered_mac: '00:16:d3:cc:00:1a' } })

    assert_equal 0, cr.client.call_count(:edit_scvmm_vm_devices)
  end

  # A running machine never rebinds a static MAC under power — the change
  # refuses; the same MAC as the adapter holds neither refuses nor writes.
  def test_an_edit_changing_the_static_mac_while_running_refuses
    cr = saved_cr(get_scvmm_vm: { VM_GUID => { id: VM_GUID, scvmm_id: SCVMM_ID, name: 'vm-1', state: :Running } },
                  get_scvmm_vm_display_summary: { network_adapters: [{ id: ADAPTER_ID,
                                                                       mac_address: '00-16-D3-CC-00-1A' }] })

    error = assert_raises(ForemanHyperv::OperationRefused) do
      cr.save_vm(VM_GUID, interfaces_attributes: { '0' => { identity: ADAPTER_ID,
                                                            registered_mac: '00:16:d3:cc:00:2b' } })
    end

    assert_includes error.message, 'Stop the virtual machine'
    assert_equal 0, cr.client.call_count(:edit_scvmm_vm_devices)
  end

  def test_an_edit_repeating_the_mac_while_running_neither_refuses_nor_writes
    cr = saved_cr(get_scvmm_vm: { VM_GUID => { id: VM_GUID, scvmm_id: SCVMM_ID, name: 'vm-1', state: :Running } },
                  get_scvmm_vm_display_summary: { network_adapters: [{ id: ADAPTER_ID,
                                                                       mac_address: '00-16-D3-CC-00-1A' }] })

    cr.save_vm(VM_GUID, interfaces_attributes: { '0' => { identity: ADAPTER_ID,
                                                          registered_mac: '00:16:d3:cc:00:1a' } })

    assert_equal 0, cr.client.call_count(:edit_scvmm_vm_devices)
  end

  # A running DYNAMIC adapter with a named MAC defers: the write waits for
  # the machine to be off — logged, never silent, and never a refusal.
  def test_an_edit_naming_a_mac_for_a_running_dynamic_adapter_defers
    cr = saved_cr(get_scvmm_vm: { VM_GUID => { id: VM_GUID, scvmm_id: SCVMM_ID, name: 'vm-1', state: :Running } },
                  get_scvmm_vm_display_summary: { network_adapters: [{ id: ADAPTER_ID }] })

    cr.save_vm(VM_GUID, interfaces_attributes: { '0' => { identity: ADAPTER_ID,
                                                          registered_mac: '00:16:d3:cc:00:2b' } })

    assert_equal 0, cr.client.call_count(:edit_scvmm_vm_devices)
  end

  def dynamic_adapter_cr(state)
    saved_cr(get_scvmm_vm: { VM_GUID => { id: VM_GUID, scvmm_id: SCVMM_ID, name: 'vm-1', state: state } },
             get_scvmm_vm_display_summary: { network_adapters: [{ id: ADAPTER_ID, mac_address: '00-16-D3-CC-00-1A',
                                                                  mac_address_type: 'Dynamic' }] })
  end

  def test_a_dynamic_adapter_becomes_static_with_the_mac_foreman_stores
    cr = dynamic_adapter_cr(:Off)

    cr.save_vm(VM_GUID, interfaces_attributes: { '0' => { compute_attributes: { identity: ADAPTER_ID },
                                                          stored_mac: '00:16:d3:cc:00:1a' } })

    assert_equal '00:16:d3:cc:00:1a', device_row(cr, 'set')[:mac_address], 'fog writes a named address as Static'
  end

  def test_the_stored_mac_waits_while_the_machine_runs_and_a_new_one_is_refused
    cr = dynamic_adapter_cr(:Running)

    %w[00:16:d3:cc:00:1a 00:16:d3:cc:00:2b].each do |stored|
      cr.save_vm(VM_GUID, interfaces_attributes: { '0' => { identity: ADAPTER_ID, stored_mac: stored } })
    end

    assert_equal 0, cr.client.call_count(:edit_scvmm_vm_devices)

    assert_raises(ForemanHyperv::OperationRefused) do
      cr.save_vm(VM_GUID, interfaces_attributes: { '0' => { identity: ADAPTER_ID,
                                                            registered_mac: '00:16:d3:cc:00:2b' } })
    end
  end

  def test_the_stored_mac_gives_way_to_a_mac_the_row_asks_for
    cr = dynamic_adapter_cr(:Off)

    cr.save_vm(VM_GUID, interfaces_attributes: { '0' => { identity: ADAPTER_ID, stored_mac: '00:16:d3:cc:00:1a',
                                                          mac_address: '00:16:d3:cc:00:2b' } })

    assert_equal '00:16:d3:cc:00:2b', device_row(cr, 'set')[:mac_address]
  end

  # A Static type WITHOUT a pool silently becomes dynamic — the type ask and the
  # pool answer are one decision, per family.
  def test_a_static_ipv4_without_a_pool_refuses
    cr = build_scvmm_cr

    error = assert_raises(ForemanHyperv::OperationRefused) do
      cr.create_vm(create_attrs(ipv4_address_type: 'Static'))
    end

    assert_includes error.message, 'IPv4'
    assert_includes error.message, 'Static IP pool'
    assert_equal 0, cr.client.call_count(:new_scvmm_vm)
  end

  def test_a_static_ipv6_without_a_pool_refuses
    cr = build_scvmm_cr

    error = assert_raises(ForemanHyperv::OperationRefused) do
      cr.create_vm(create_attrs(ipv6_address_type: 'Static'))
    end

    assert_includes error.message, 'IPv6'
    assert_includes error.message, 'Static IP pool'
    assert_equal 0, cr.client.call_count(:new_scvmm_vm)
  end

  def test_a_dynamic_address_type_without_a_pool_rides
    cr = build_scvmm_cr(new_scvmm_vm: completed_answer)

    cr.create_vm(create_attrs(ipv4_address_type: 'Dynamic', ipv6_address_type: 'Dynamic'))

    assert_equal 1, cr.client.call_count(:new_scvmm_vm)
  end

  def test_a_new_nic_row_adds_then_grants
    cr = saved_cr(get_scvmm_vm_display_summary: { network_adapters: [] })

    cr.save_vm(VM_GUID, interfaces_attributes: { '1' => { mac_address_pool_id: MAC_POOL_ID } })

    assert_equal MAC_POOL_ID, device_row(cr, 'add')[:mac_address_pool]
  end

  # A dynamic address is one Foreman does not know: the add asks for a MAC.
  def test_a_new_nic_row_without_a_mac_or_a_pool_refuses_before_any_wire
    cr = saved_cr(get_scvmm_vm_display_summary: { network_adapters: [] })

    error = assert_raises(ForemanHyperv::OperationRefused) do
      cr.save_vm(VM_GUID, processor_count: 4, interfaces_attributes: { '1' => { vm_network_id: NETWORK_ID } })
    end

    assert_includes error.message, 'needs a MAC address'
    assert_equal 0, cr.client.call_count(:set_scvmm_vm)
    assert_equal 0, cr.client.call_count(:edit_scvmm_vm_devices)
  end

  # ---- one read and one write, whatever the number of rows ----------------------

  DRIVE_ID = '5c6d7e8f-9a0b-41c2-d3e4-f5a6b7c8d9e0'
  SECOND_ADAPTER_ID = '1b2c3d4e-5f60-4718-8293-a4b5c6d7e8f9'
  GIB = 1_073_741_824

  def device_summary
    { network_adapters: [{ id: ADAPTER_ID, mac_address: '00-16-D3-CC-00-1A' },
                         { id: SECOND_ADAPTER_ID, mac_address: '00-16-D3-CC-00-1B' }],
      hard_drives: [{ id: DRIVE_ID, size: 32 * GIB }] }
  end

  def test_four_adapters_and_two_disks_cost_one_read_and_one_write
    cr = saved_cr(get_scvmm_vm_display_summary: device_summary)

    cr.save_vm(VM_GUID,
               interfaces_attributes: {
                 '0' => { identity: ADAPTER_ID, vm_network_id: NETWORK_ID },
                 '1' => { identity: SECOND_ADAPTER_ID, _destroy: '1' },
                 '2' => { vm_network_id: NETWORK_ID, registered_mac: '00:16:d3:cc:00:1c' },
                 '3' => { vm_network_id: NETWORK_ID, registered_mac: '00:16:d3:cc:00:1d' }
               },
               volumes_attributes: { '0' => { id: DRIVE_ID, size: 64 * GIB },
                                     '1' => { bus: '0', lun: '2', name: 'data2', size: GIB } })

    assert_equal 1, cr.client.call_count(:get_scvmm_vm_display_summary)
    assert_equal 1, cr.client.call_count(:edit_scvmm_vm_devices)
    sent = cr.client.last_kwargs(:edit_scvmm_vm_devices)
    assert_equal %w[set remove add add], sent[:network_adapters].pluck(:action)
    assert_equal %w[expand add], sent[:hard_drives].pluck(:action)
  end

  def test_an_mb_form_expansion_rounds_up_to_a_whole_gib
    current_bytes = 16_000 * 1_048_576
    cr = saved_cr(get_scvmm_vm_display_summary: {
                    network_adapters: [],
                    hard_drives: [{ id: DRIVE_ID, size: current_bytes }]
                  })

    cr.save_vm(VM_GUID,
               'volumes_attributes' => { '0' => { 'id' => DRIVE_ID, 'size' => current_bytes.to_s,
                                                  'size_mb' => '20000' } })

    sent = cr.client.last_kwargs(:edit_scvmm_vm_devices)
    assert_equal [{ action: 'expand', hard_disk_drive_id: DRIVE_ID, size: 20 * GIB }], sent[:hard_drives]
  end

  def test_an_unchanged_mb_form_row_does_not_expand_the_disk
    current_bytes = 16_000 * 1_048_576
    cr = saved_cr(get_scvmm_vm_display_summary: {
                    network_adapters: [],
                    hard_drives: [{ id: DRIVE_ID, size: current_bytes }]
                  })

    cr.save_vm(VM_GUID,
               'volumes_attributes' => { '0' => { 'id' => DRIVE_ID, 'size' => current_bytes.to_s,
                                                  'size_mb' => '16000' } })

    assert_equal 0, cr.client.call_count(:edit_scvmm_vm_devices)
  end

  def test_a_refused_row_stops_the_whole_save_before_any_write
    cr = saved_cr(get_scvmm_vm_display_summary: device_summary)

    assert_raises(ForemanHyperv::OperationRefused) do
      cr.save_vm(VM_GUID, processor_count: 4,
                          interfaces_attributes: { '0' => { identity: ADAPTER_ID, _destroy: '1' } },
                          volumes_attributes: { '0' => { id: DRIVE_ID, size: 16 * GIB } })
    end

    assert_equal 0, cr.client.call_count(:set_scvmm_vm)
    assert_equal 0, cr.client.call_count(:edit_scvmm_vm_devices)
  end

  def test_an_unfinished_device_edit_names_the_failed_step
    steps = [{ name: 'remove_adapter', target: "adapter #{ADAPTER_ID}", result: 'done', message: nil },
             { name: 'expand_disk', target: "disk #{DRIVE_ID}", result: 'failed', message: 'the disk is busy' }]
    cr = saved_cr(get_scvmm_vm_display_summary: device_summary,
                  edit_scvmm_vm_devices: { steps: steps, completed: false })

    error = assert_raises(ForemanHyperv::OperationRefused) do
      cr.save_vm(VM_GUID, interfaces_attributes: { '0' => { identity: ADAPTER_ID, _destroy: '1' } },
                          volumes_attributes: { '0' => { id: DRIVE_ID, size: 64 * GIB } })
    end

    assert_includes error.message, "expand_disk (disk #{DRIVE_ID}): the disk is busy"
    assert_includes error.message, 'already on the machine'
  end

  def test_an_update_of_a_refused_intent_never_reaches_the_wire
    cr = saved_cr(get_scvmm_vm_display_summary: { network_adapters: [] })

    # A GUID-shaped network the fabric does not name: past the input gate
    # (GUID-only), the membership gate refuses — still before any wire.
    unknown_network = 'aaaaaaaa-bbbb-4ccc-8ddd-eeeeffffffff'
    assert_raises(ForemanHyperv::OperationRefused) do
      cr.save_vm(VM_GUID, interfaces_attributes: { '0' => { identity: ADAPTER_ID,
                                                            vm_network_id: unknown_network } })
    end
    assert_equal 0, cr.client.call_count(:edit_scvmm_vm_devices)
  end

  # ---- the edit seam's LS immutability: a bind/rebind/unbind refuses, the
  # same-binding edit rides (Set- carries no logical-switch parameter) --------

  def saved_ls_cr(current = SWITCH_ID)
    adapters = [{ id: ADAPTER_ID }]
    adapters.first[:logical_switch_id] = current if current
    cr = saved_cr(get_scvmm_vm_display_summary: { network_adapters: adapters })
    cr.stubs(:scvmm_logical_switches).returns(
      [{ id: SWITCH_ID, name: 'switch-1' }, { id: OTHER_SWITCH_ID, name: 'switch-2' }]
    )
    cr
  end

  def test_an_edit_that_rebinds_the_logical_switch_refuses_before_any_wire
    cr = saved_ls_cr

    error = assert_raises(ForemanHyperv::OperationRefused) do
      cr.save_vm(VM_GUID, interfaces_attributes: { '0' => { identity: ADAPTER_ID,
                                                            logical_switch_id: OTHER_SWITCH_ID } })
    end

    assert_includes error.message, 'cannot be changed'
    assert_includes error.message, 'recreate'
    assert_equal 0, cr.client.call_count(:edit_scvmm_vm_devices)
  end

  def test_an_edit_in_the_compute_attributes_shape_refuses_the_same_rebind
    cr = saved_ls_cr

    error = assert_raises(ForemanHyperv::OperationRefused) do
      cr.save_vm(VM_GUID, interfaces_attributes: { '0' => { compute_attributes:
        { identity: ADAPTER_ID, logical_switch_id: OTHER_SWITCH_ID } } })
    end

    assert_includes error.message, 'cannot be changed'
    assert_equal 0, cr.client.call_count(:edit_scvmm_vm_devices)
  end

  def test_an_edit_that_clears_the_logical_switch_refuses_the_unbind
    cr = saved_ls_cr

    error = assert_raises(ForemanHyperv::OperationRefused) do
      cr.save_vm(VM_GUID, interfaces_attributes: { '0' => { identity: ADAPTER_ID, vm_network_id: NETWORK_ID,
                                                            logical_switch_id: '' } })
    end

    assert_includes error.message, 'cannot be changed'
    assert_equal 0, cr.client.call_count(:edit_scvmm_vm_devices)
  end

  def test_a_blank_logical_switch_on_a_row_naming_no_binding_asks_nothing
    cr = saved_ls_cr

    cr.save_vm(VM_GUID, interfaces_attributes: { '0' => { identity: ADAPTER_ID, logical_switch_id: '' } })

    assert_equal 0, cr.client.call_count(:edit_scvmm_vm_devices),
                 'an identity-only resubmission is not an unbind ask'
  end

  # The host edit resubmits every adapter by identity alone — the binding
  # fields render blank — so a disk-only edit must reach the disk, not be
  # vetoed by the adapter the operator never touched.
  def test_a_disk_only_edit_with_identity_only_adapter_rows_expands_the_disk
    cr = saved_cr(get_scvmm_vm_display_summary: {
                    network_adapters: [{ id: ADAPTER_ID, vm_network_id: NETWORK_ID,
                                         logical_switch_id: SWITCH_ID, mac_address: '00-16-D3-CC-00-1A' }],
                    hard_drives: [{ id: DRIVE_ID, size: 32 * GIB }]
                  })

    cr.save_vm(VM_GUID,
               interfaces_attributes: { '0' => { identity: ADAPTER_ID, vm_network_id: '', vm_subnet_id: '',
                                                 logical_switch_id: '', port_classification_id: '' } },
               volumes_attributes: { '0' => { id: DRIVE_ID, size: 64 * GIB } })

    assert_equal 1, cr.client.call_count(:edit_scvmm_vm_devices)
    sent = cr.client.last_kwargs(:edit_scvmm_vm_devices)
    assert_empty sent[:network_adapters], 'the untouched adapter sends no Set-'
    assert_equal [{ action: 'expand', hard_disk_drive_id: DRIVE_ID, size: 64 * GIB }], sent[:hard_drives]
  end

  def test_an_edit_naming_the_same_switch_in_another_case_proceeds
    cr = saved_ls_cr

    cr.save_vm(VM_GUID, interfaces_attributes: { '0' => { identity: ADAPTER_ID,
                                                          logical_switch_id: SWITCH_ID.upcase } })

    assert_equal 0, cr.client.call_count(:edit_scvmm_vm_devices),
                 'a GUID is a GUID in either case; the resubmission is not a rebind'
  end

  # The host form's nested shape, string-keyed at the wire: the same
  # resubmission, carrying the disk edit that must reach it.
  def test_a_disk_only_edit_in_the_nested_string_shape_expands_the_disk
    cr = saved_cr(get_scvmm_vm_display_summary: {
                    network_adapters: [{ id: ADAPTER_ID, vm_network_id: NETWORK_ID,
                                         logical_switch_id: SWITCH_ID, mac_address: '00-16-D3-CC-00-1A' }],
                    hard_drives: [{ id: DRIVE_ID, size: 32 * GIB }]
                  })

    cr.save_vm(VM_GUID,
               'interfaces_attributes' => { '0' => { 'id' => '5',
                                                     'compute_attributes' => { 'identity' => ADAPTER_ID,
                                                                               'vm_network_id' => '',
                                                                               'vm_subnet_id' => '',
                                                                               'logical_switch_id' => '',
                                                                               'port_classification_id' => '' } } },
               'volumes_attributes' => { '0' => { 'id' => DRIVE_ID, 'size' => (64 * GIB).to_s } })

    assert_equal 1, cr.client.call_count(:edit_scvmm_vm_devices)
    sent = cr.client.last_kwargs(:edit_scvmm_vm_devices)
    assert_empty sent[:network_adapters]
    assert_equal [{ action: 'expand', hard_disk_drive_id: DRIVE_ID, size: 64 * GIB }], sent[:hard_drives]
  end

  # The identity-only extreme: no binding keys at all, only the identity.
  def test_a_disk_only_edit_with_identity_only_rows_expands_the_disk
    cr = saved_cr(get_scvmm_vm_display_summary: {
                    network_adapters: [{ id: ADAPTER_ID, vm_network_id: NETWORK_ID,
                                         logical_switch_id: SWITCH_ID, mac_address: '00-16-D3-CC-00-1A' }],
                    hard_drives: [{ id: DRIVE_ID, size: 32 * GIB }]
                  })

    cr.save_vm(VM_GUID,
               interfaces_attributes: { '0' => { identity: ADAPTER_ID } },
               volumes_attributes: { '0' => { id: DRIVE_ID, size: 64 * GIB } })

    assert_equal 1, cr.client.call_count(:edit_scvmm_vm_devices)
    sent = cr.client.last_kwargs(:edit_scvmm_vm_devices)
    assert_empty sent[:network_adapters]
    assert_equal [{ action: 'expand', hard_disk_drive_id: DRIVE_ID, size: 64 * GIB }], sent[:hard_drives]
  end

  # One untouched LS-bound adapter must not veto a real change on its
  # neighbour, nor the disk edit riding the same save.
  def test_an_untouched_adapter_does_not_veto_a_neighbour_change_or_a_disk_edit
    cr = saved_cr(get_scvmm_vm_display_summary: {
                    network_adapters: [{ id: ADAPTER_ID, vm_network_id: NETWORK_ID,
                                         logical_switch_id: SWITCH_ID, mac_address: '00-16-D3-CC-00-1A' },
                                       { id: SECOND_ADAPTER_ID, vm_network_id: NETWORK_ID,
                                         mac_address: '00-16-D3-CC-00-1B' }],
                    hard_drives: [{ id: DRIVE_ID, size: 32 * GIB }]
                  })
    cr.stubs(:scvmm_vm_networks).returns([{ id: NETWORK_ID, name: 'net-1', isolation_type: 'NoIsolation' },
                                          { id: OTHER_NETWORK_ID, name: 'net-2', isolation_type: 'NoIsolation' }])

    cr.save_vm(VM_GUID,
               interfaces_attributes: {
                 '0' => { identity: ADAPTER_ID, vm_network_id: '', logical_switch_id: '' },
                 '1' => { identity: SECOND_ADAPTER_ID, vm_network_id: OTHER_NETWORK_ID }
               },
               volumes_attributes: { '0' => { id: DRIVE_ID, size: 64 * GIB } })

    assert_equal 1, cr.client.call_count(:get_scvmm_vm_display_summary)
    assert_equal 1, cr.client.call_count(:edit_scvmm_vm_devices)
    sent = cr.client.last_kwargs(:edit_scvmm_vm_devices)
    assert_equal [{ action: 'set', network_adapter_id: SECOND_ADAPTER_ID,
                    revoke_ip_addresses: [], vm_network: OTHER_NETWORK_ID }], sent[:network_adapters]
    assert_equal [{ action: 'expand', hard_disk_drive_id: DRIVE_ID, size: 64 * GIB }], sent[:hard_drives]
  end

  def test_an_edit_that_names_a_switch_the_adapter_does_not_have_refuses_the_bind
    cr = saved_ls_cr(nil)

    error = assert_raises(ForemanHyperv::OperationRefused) do
      cr.save_vm(VM_GUID, interfaces_attributes: { '0' => { identity: ADAPTER_ID,
                                                            logical_switch_id: SWITCH_ID } })
    end

    assert_includes error.message, 'cannot be changed'
    assert_equal 0, cr.client.call_count(:edit_scvmm_vm_devices)
  end

  def test_an_edit_against_an_unanswered_adapter_row_refuses_the_ls_ask_fail_closed
    cr = saved_cr(get_scvmm_vm_display_summary: { network_adapters: [] })

    error = assert_raises(ForemanHyperv::OperationRefused) do
      cr.save_vm(VM_GUID, interfaces_attributes: { '0' => { identity: ADAPTER_ID,
                                                            logical_switch_id: SWITCH_ID } })
    end

    assert_includes error.message, 'cannot be changed'
    assert_equal 0, cr.client.call_count(:edit_scvmm_vm_devices)
  end

  def test_an_edit_that_names_the_binding_the_adapter_already_carries_proceeds
    cr = saved_ls_cr

    cr.save_vm(VM_GUID, interfaces_attributes: { '0' => { identity: ADAPTER_ID,
                                                          logical_switch_id: SWITCH_ID } })

    # The same binding is no rebind: no refusal. And a binding-only edit
    # composes no Set- at all — Set- carries no LS parameter, so the edit
    # rides no wire. The test below pins that a Set- riding a real edit
    # still never mispasses a binding.
    assert_equal 0, cr.client.call_count(:edit_scvmm_vm_devices)
  end

  def test_an_edit_that_resubmits_the_switch_and_its_port_classification_proceeds
    cr = saved_ls_cr

    cr.save_vm(VM_GUID, interfaces_attributes: { '0' => { identity: ADAPTER_ID, logical_switch_id: SWITCH_ID,
                                                          port_classification_id: PORT_CLASS_ID } })

    kwargs = device_row(cr, 'set')
    assert_equal PORT_CLASS_ID, kwargs[:port_classification]
  end

  def test_an_edit_that_names_no_logical_switch_rides_without_touching_the_binding
    cr = saved_ls_cr

    cr.save_vm(VM_GUID, interfaces_attributes: { '0' => { identity: ADAPTER_ID,
                                                          vm_network_id: NETWORK_ID } })

    kwargs = device_row(cr, 'set')
    assert_not kwargs.key?(:logical_switch)
    assert_not kwargs.key?(:logical_network)
  end

  # ---- the add seam's LS refusal: an add naming a switch refuses before any
  # wire (no parameter set binds a machine with one); a blank ask rides ----

  def test_a_new_nic_row_that_names_a_logical_switch_refuses_before_any_wire
    cr = saved_cr(get_scvmm_vm_display_summary: { network_adapters: [] })

    error = assert_raises(ForemanHyperv::OperationRefused) do
      cr.save_vm(VM_GUID, interfaces_attributes: { '1' => { logical_switch_id: SWITCH_ID } })
    end

    assert_includes error.message, 'cannot be added'
    assert_includes error.message, 'refused, not dropped'
    assert_equal 0, cr.client.call_count(:edit_scvmm_vm_devices)
  end

  def test_a_new_nic_row_in_the_compute_attributes_shape_refuses_the_same_ask
    cr = saved_cr(get_scvmm_vm_display_summary: { network_adapters: [] })

    error = assert_raises(ForemanHyperv::OperationRefused) do
      cr.save_vm(VM_GUID, interfaces_attributes: { '1' => { compute_attributes:
        { logical_switch_id: SWITCH_ID } } })
    end

    assert_includes error.message, 'cannot be added'
    assert_equal 0, cr.client.call_count(:edit_scvmm_vm_devices)
  end

  def test_a_new_nic_row_without_a_logical_switch_rides_without_the_carry
    cr = saved_cr(get_scvmm_vm_display_summary: { network_adapters: [] })

    cr.save_vm(VM_GUID, interfaces_attributes: { '1' => { vm_network_id: NETWORK_ID, mac_address: EXPLICIT_MAC } })

    kwargs = device_row(cr, 'add')
    assert_equal NETWORK_ID, kwargs[:vm_network], 'the network ask rides the add verb'
    assert_not kwargs.key?(:logical_switch), 'the wire-dead carry is deleted, not renamed'
    assert_not kwargs.key?(:logical_network)
  end

  # The host-update's own row shape — STRING keys with the ask nested under
  # compute_attributes, exactly what the host hook copies and core hands
  # save_vm. The flat row above pins the LS absence; this pins the network
  # RIDE through the production shape end-to-end.
  def test_a_host_update_row_in_its_production_shape_carries_the_network_to_the_add_verb
    cr = saved_cr(get_scvmm_vm_display_summary: { network_adapters: [] })

    cr.save_vm(VM_GUID, 'interfaces_attributes' => { '1' =>
      { 'registered_mac' => '00:16:d3:cc:00:1c', 'compute_attributes' => { 'vm_network_id' => NETWORK_ID } } })

    kwargs = device_row(cr, 'add')
    assert_equal NETWORK_ID, kwargs[:vm_network], 'the network ask reaches the verb'
    assert_equal '00:16:d3:cc:00:1c', kwargs[:mac_address], 'the adapter gets the MAC address Foreman holds'
  end

  def test_a_new_nic_row_with_a_blank_logical_switch_asks_nothing_and_rides
    cr = saved_cr(get_scvmm_vm_display_summary: { network_adapters: [] })

    cr.save_vm(VM_GUID, interfaces_attributes: { '1' => { logical_switch_id: '', mac_address: EXPLICIT_MAC } })

    kwargs = device_row(cr, 'add')
    assert_not kwargs.key?(:logical_switch)
  end
end
