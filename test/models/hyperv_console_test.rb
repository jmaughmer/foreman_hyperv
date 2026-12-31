# frozen_string_literal: true

require 'test_helper'
require_relative '../support/winrm_budget_helper'
require_relative '../support/recording_client'

class HypervConsoleTest < ActiveSupport::TestCase
  include WinRmBudgetHelper

  VM_ID = '94f8b7b0-2a1d-4a1d-9f2e-6c0f1d2e3a4b'
  SCVMM_ID = 'aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee'
  DEFAULT_URL = 'http://hv1.example.com:5985/wsman'

  def build_cr(mode: 'direct', url: DEFAULT_URL)
    cr = ForemanHyperv::Hyperv.new(name: 'test-cr', url: url, user: 'u', password: 'p')
    cr.hyperv_management_mode = mode
    cr
  end

  def vm_double(client: nil, owner: 'HV1', clustered: false, ready: true, id: VM_ID, name: 'web1')
    stub('vm', id: id, computer_name: owner, service: client, name: name).tap do |vm|
      vm.stubs(:ready?).returns(ready)
      vm.stubs(:clustered?).returns(clustered)
    end
  end

  def client_and_vm(**options)
    answers = {}
    client = TestSupport::RecordingFogDouble.new(answers)
    vm = vm_double(client: client, **options)
    servers = stub('servers')
    servers.stubs(:get).returns(vm)
    answers[:servers] = servers
    [client, vm]
  end

  def scvmm_host_row(name: 'HV1', fqdn: 'hv1.example.com.')
    { name: name, computer_name: name, host_name: name, fqdn: fqdn }
  end

  def console_with_overrides(owner:, overrides:, discovered: '198.51.100.99')
    cr = build_cr
    cr.stubs(:find_vm_by_uuid).returns(vm_double(owner: owner))
    cr.stubs(:endpoint_host_name).returns(nil)
    cr.node_routing.stubs(:discovered_address).returns(discovered)
    cr.hyperv_console_overrides = overrides
    cr.console(VM_ID)
  end

  def assert_refusal_without_wire(cr, message, uuid: VM_ID)
    client = TestSupport::RecordingFogDouble.new
    cr.stubs(:client).returns(client)
    assert_max_winrm_calls(client, max_shells: 0, max_wql: 0) do
      error = assert_raises(ForemanHyperv::OperationRefused) { cr.console(uuid) }
      assert_instance_of ForemanHyperv::OperationRefused, error
      assert_includes error.message, message
    end
  end

  def test_display_type_defaults_and_normalizes
    cr = build_cr
    assert_equal 'hyperv', cr.display_type

    cr.display_type = nil
    assert_equal 'hyperv', cr.display_type
    cr.display_type = ' '
    assert_equal 'hyperv', cr.display_type

    cr.display_type = ' HYPERV '
    assert_equal 'hyperv', cr.display_type
    cr.valid?
    assert_empty cr.errors[:display_type]
  end

  def test_display_type_rejects_vnc
    cr = build_cr
    cr.display_type = 'vnc'
    cr.valid?
    assert_includes cr.errors[:display_type], 'not supported by this compute resource'
  end

  def test_hyperv_console_overrides_accepts_supported_targets
    ['NODE = host', 'NODE = host:2180', 'NODE = [2001:db8::10]:2180'].each do |value|
      cr = build_cr
      cr.hyperv_console_overrides = value
      cr.valid?
      assert_empty cr.errors[:hyperv_console_overrides], value
    end
  end

  def test_hyperv_console_overrides_rejects_malformed_values
    ['NODE host', 'NODE = http://host', 'NODE = host:0', 'NODE = host:70000'].each do |value|
      cr = build_cr
      cr.hyperv_console_overrides = value
      cr.valid?
      refute cr.errors[:hyperv_console_overrides].empty?, value
    end
  end

  def test_hyperv_console_overrides_setter_stores_presence
    cr = build_cr
    assert_nil cr.hyperv_console_overrides

    cr.hyperv_console_overrides = ''
    assert_nil cr.hyperv_console_overrides
    cr.hyperv_console_overrides = 'NODE = host'
    assert_equal 'NODE = host', cr.hyperv_console_overrides
  end

  def test_updating_overrides_in_memory_changes_console_target
    cr = build_cr
    cr.stubs(:find_vm_by_uuid).returns(vm_double(owner: 'NODE'))
    cr.hyperv_console_overrides = 'NODE = 198.51.100.10:2180'
    first = cr.console(VM_ID)

    cr.hyperv_console_overrides = 'NODE = 198.51.100.11:2181'
    second = cr.console(VM_ID)

    assert_equal ['198.51.100.10', 2180], first.values_at(:host, :port)
    assert_equal ['198.51.100.11', 2181], second.values_at(:host, :port)
  end

  def test_direct_standalone_hostname_and_ip_use_endpoint_within_wire_budget
    {
      'http://hv-sa1.example.com:5985/wsman' => 'hv-sa1.example.com',
      'http://198.51.100.10:5985/wsman' => '198.51.100.10'
    }.each do |url, expected_host|
      client, = client_and_vm(owner: 'HV-SA1', clustered: false)
      cr = build_cr(url: url)
      cr.stubs(:client).returns(client)

      descriptor = assert_max_winrm_calls(client, max_shells: 1, max_wql: 0) { cr.console(VM_ID) }

      assert_equal expected_host, descriptor[:host]
      assert_equal 2179, descriptor[:port]
    end
  end

  def test_direct_cluster_endpoint_node_uses_endpoint_address
    client, = client_and_vm(owner: 'HV1', clustered: true)
    cr = build_cr
    cr.stubs(:client).returns(client)

    descriptor = cr.console(VM_ID)

    assert_equal 'hv1.example.com', descriptor[:host]
    assert_equal 2179, descriptor[:port]
  end

  def test_direct_cluster_non_endpoint_node_uses_node_override_without_winrm_port
    client, = client_and_vm(owner: 'HV2', clustered: true)
    cr = build_cr
    cr.stubs(:client).returns(client)
    cr.hyperv_node_overrides = 'hv2 = 198.51.100.12:5986'

    descriptor = cr.console(VM_ID)

    assert_equal '198.51.100.12', descriptor[:host]
    assert_equal 2179, descriptor[:port]
  end

  def test_direct_cluster_non_endpoint_node_uses_discovered_address
    client, = client_and_vm(owner: 'HV2', clustered: true)
    cr = build_cr
    cr.stubs(:client).returns(client)
    cr.node_routing.stubs(:discovered_address).returns('198.51.100.12')

    descriptor = cr.console(VM_ID)

    assert_equal '198.51.100.12', descriptor[:host]
    assert_equal 2179, descriptor[:port]
  end

  def test_direct_discovered_ipv6_address_is_bracketed
    cr = build_cr
    cr.stubs(:find_vm_by_uuid).returns(vm_double(owner: 'HV1'))
    cr.stubs(:endpoint_host_name).returns(nil)
    cr.node_routing.stubs(:discovered_address).returns('2001:db8::10')

    assert_equal '[2001:db8::10]', cr.console(VM_ID)[:host]
  end

  def test_console_overrides_beat_endpoint_node_overrides_and_scvmm_fabric
    cr = build_cr(mode: 'scvmm')
    cr.stubs(:find_vm_by_uuid).returns(vm_double(owner: 'HV1'))
    cr.hyperv_node_overrides = 'hv1 = 198.51.100.12:5986'
    cr.hyperv_console_overrides = 'hv1 = 198.51.100.50:2180'
    cr.instance_variable_set(:@scvmm_fabric, { hosts: [scvmm_host_row] })

    descriptor = cr.console(VM_ID)

    assert_equal '198.51.100.50', descriptor[:host]
    assert_equal 2180, descriptor[:port]
  end

  def test_console_override_ipv6_is_not_double_bracketed
    descriptor = console_with_overrides(owner: 'HV1', overrides: 'hv1 = [2001:db8::10]:2180')

    assert_equal '[2001:db8::10]', descriptor[:host]
    assert_equal 2180, descriptor[:port]
  end

  def test_console_override_exact_match_beats_short_label_match
    overrides = "hv1 = 198.51.100.10\nhv1.example.com = 198.51.100.20"
    descriptor = console_with_overrides(owner: 'hv1.example.com', overrides: overrides)

    assert_equal '198.51.100.20', descriptor[:host]
  end

  def test_console_override_unambiguous_short_label_fallback_in_both_directions
    fqdn_map = 'hv1.example.com = 198.51.100.10'
    short_map = 'hv1 = 198.51.100.10'

    assert_equal '198.51.100.10', console_with_overrides(owner: 'HV1', overrides: fqdn_map)[:host]
    assert_equal '198.51.100.10',
                 console_with_overrides(owner: 'hv1.example.com', overrides: short_map)[:host]
  end

  def test_console_override_ambiguous_short_label_falls_through
    overrides = "hv1.a.example.com = 198.51.100.10\nhv1.b.example.com = 198.51.100.11"
    descriptor = console_with_overrides(owner: 'HV1', overrides: overrides)

    assert_equal '198.51.100.99', descriptor[:host]
  end

  def test_console_override_does_not_short_label_match_ip_literals
    descriptor = console_with_overrides(owner: '192.0.2.10', overrides: '192 = 198.51.100.10')
    assert_equal '198.51.100.99', descriptor[:host]

    descriptor = console_with_overrides(owner: '192.0.2.11', overrides: '192.0.2.10 = 198.51.100.10')
    assert_equal '198.51.100.99', descriptor[:host]
  end

  def test_scvmm_lookup_uses_hyperv_vm_id_in_descriptor
    cr = build_cr(mode: 'scvmm')
    cr.stubs(:find_vm_by_uuid).with(SCVMM_ID).returns(vm_double(owner: 'HV1'))
    cr.hyperv_node_overrides = 'hv1 = 198.51.100.12:5986'

    descriptor = cr.console(SCVMM_ID)

    assert_equal VM_ID, descriptor[:vm_id]
    refute_equal SCVMM_ID, descriptor[:vm_id]
  end

  def test_scvmm_node_override_beats_warm_fabric_and_drops_winrm_port
    cr = build_cr(mode: 'scvmm')
    cr.stubs(:find_vm_by_uuid).returns(vm_double(owner: 'HV1'))
    cr.hyperv_node_overrides = 'hv1 = 198.51.100.12:5986'
    cr.instance_variable_set(:@scvmm_fabric, { hosts: [scvmm_host_row(fqdn: 'fabric.example.com.')] })

    descriptor = cr.console(VM_ID)

    assert_equal '198.51.100.12', descriptor[:host]
    assert_equal 2179, descriptor[:port]
  end

  def test_scvmm_warm_fabric_matches_short_name_without_wire
    cr = build_cr(mode: 'scvmm')
    cr.stubs(:find_vm_by_uuid).returns(vm_double(owner: 'HV1'))
    client = TestSupport::RecordingFogDouble.new
    cr.stubs(:client).returns(client)
    rows = [scvmm_host_row(name: 'OTHER', fqdn: 'other.example.com.'), scvmm_host_row]
    cr.instance_variable_set(:@scvmm_fabric, { hosts: rows })

    descriptor = assert_max_winrm_calls(client, max_shells: 0, max_wql: 0) { cr.console(VM_ID) }

    assert_equal 'hv1.example.com', descriptor[:host]
  end

  def test_scvmm_fast_cache_matches_host_row
    cr = build_cr(mode: 'scvmm')
    cr.stubs(:find_vm_by_uuid).returns(vm_double(owner: 'HV1'))
    cr.stubs(:scvmm_fabric_group_read).with(:fast).returns({ data: { hosts: [scvmm_host_row] } })

    assert_equal 'hv1.example.com', cr.console(VM_ID)[:host]
  end

  def test_scvmm_cold_cache_falls_back_to_owner_without_wire
    cr = build_cr(mode: 'scvmm')
    cr.stubs(:find_vm_by_uuid).returns(vm_double(owner: 'hv1.'))
    client = TestSupport::RecordingFogDouble.new
    cr.stubs(:client).returns(client)
    cr.stubs(:scvmm_fabric_group_read).with(:fast).returns(nil)
    cr.expects(:endpoint_serves_node?).never
    cr.node_routing.expects(:discovered_address).never

    descriptor = assert_max_winrm_calls(client, max_shells: 0, max_wql: 0) { cr.console(VM_ID) }

    assert_equal 'hv1', descriptor[:host]
  end

  def test_off_vm_is_refused_without_wire
    cr = build_cr
    cr.stubs(:find_vm_by_uuid).returns(vm_double(ready: false))

    assert_refusal_without_wire(cr, ForemanHyperv::VMConsole::CONSOLE_NOT_RUNNING_REFUSAL)
  end

  def test_bootdisk_ride_vm_is_refused_without_wire
    cr = build_cr
    cr.bootdisk_ride.stubs(:active?).with(VM_ID).returns({ vm_id: VM_ID })

    assert_refusal_without_wire(cr, ForemanHyperv::VMConsole::CONSOLE_NOT_RUNNING_REFUSAL)
  end

  def test_scvmm_under_creation_vm_is_refused_without_wire
    cr = build_cr(mode: 'scvmm')
    cr.stubs(:find_vm_by_uuid).returns(vm_double(id: nil, ready: false))

    assert_refusal_without_wire(cr, ForemanHyperv::VMConsole::CONSOLE_NOT_RUNNING_REFUSAL)
  end

  def test_running_vm_with_blank_id_is_refused_without_wire
    cr = build_cr
    cr.stubs(:find_vm_by_uuid).returns(vm_double(id: ''))

    assert_refusal_without_wire(cr, ForemanHyperv::VMConsole::CONSOLE_MISSING_VM_ID_REFUSAL)
  end

  def test_running_vm_with_blank_owner_is_refused_without_wire
    cr = build_cr
    cr.stubs(:find_vm_by_uuid).returns(vm_double(owner: ''))

    assert_refusal_without_wire(cr, ForemanHyperv::VMConsole::CONSOLE_NO_OWNER_REFUSAL)
  end

  def test_unusable_host_is_refused
    cr = build_cr
    cr.stubs(:find_vm_by_uuid).returns(vm_double(owner: "bad host\n"))
    cr.stubs(:endpoint_host_name).returns(nil)
    cr.node_routing.stubs(:discovered_address).returns("bad host\n")

    error = assert_raises(ForemanHyperv::OperationRefused) { cr.console(VM_ID) }

    assert_match(/not a usable host name or IP address/, error.message)
    assert_match(/bad host/, error.message)
  end

  def test_invalid_port_in_stored_overrides_is_refused
    cr = build_cr
    cr.stubs(:find_vm_by_uuid).returns(vm_double(owner: 'HV1'))
    cr.attrs[:hyperv_console_overrides] = 'hv1 = hv1.example.com:99999'

    error = assert_raises(ForemanHyperv::OperationRefused) { cr.console(VM_ID) }

    assert_match(/99999/, error.message)
  end

  def test_stale_cluster_route_recovers_with_new_owner
    client = TestSupport::RecordingFogDouble.new
    cr = build_cr
    cr.stubs(:client).returns(client)
    old_vm = vm_double(client: client, owner: 'HV1', clustered: true)
    new_vm = vm_double(client: client, owner: 'HV2', clustered: true)
    cr.stubs(:find_vm_by_uuid).returns(old_vm, new_vm)
    cr.hyperv_node_overrides = 'hv2 = 198.51.100.12:5986'

    stale = cr.console(VM_ID)
    recovered = cr.console(VM_ID)

    assert_equal 'hv1.example.com', stale[:host]
    assert_equal '198.51.100.12', recovered[:host]
    assert_equal 2179, recovered[:port]
  end

  def test_node_map_parse_skips_blank_and_malformed_lines
    text = <<~TEXT

      NODE1 = host
      invalid
       = host
      NODE2 =
      NODE3 = [2001:db8::10]:2180
    TEXT
    expected = { 'node1' => 'host', 'node3' => '[2001:db8::10]:2180' }

    assert_equal expected, ForemanHyperv::NodeMap.parse(text)
    assert_equal 'node1', ForemanHyperv::NodeMap.normalize_key(' NODE1. ')
  end

  def test_node_map_recognizes_ip_literals
    assert ForemanHyperv::NodeMap.ip_literal?('192.0.2.10')
    assert ForemanHyperv::NodeMap.ip_literal?('2001:db8::10')
    assert ForemanHyperv::NodeMap.ip_literal?('[2001:db8::10]')
    refute ForemanHyperv::NodeMap.ip_literal?('hv1.example.com')
  end

  def test_node_map_lookup_handles_blank_input_and_disabled_fallback
    map = { 'hv1.example.com' => '198.51.100.10' }

    assert_nil ForemanHyperv::NodeMap.lookup(nil, 'hv1')
    assert_nil ForemanHyperv::NodeMap.lookup({}, 'hv1')
    assert_nil ForemanHyperv::NodeMap.lookup(map, '')
    assert_nil ForemanHyperv::NodeMap.lookup(map, '.')
    assert_nil ForemanHyperv::NodeMap.lookup(map, 'HV1', short_label_fallback: false)
  end
end
