# frozen_string_literal: true

require 'test_helper'
require 'active_support/test_case'
require_relative '../support/scvmm_lifecycle_double'

# One SCVMM edit at a time: the form's values go back with a single field
# changed. Foreman must notice the change, and SCVMM must receive that change
# and no other. A new field on either form fails here until it has a case.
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

class HypervScvmmEditRoundTripTest < ActiveSupport::TestCase
  alias assert_not refute

  GIB = 1024 * 1024 * 1024
  VM_GUID = '6cc7ff7b-2d34-4b52-8f97-5f0fef77e04e'
  SCVMM_ID = '0f9e8d7c-6b5a-4938-2c1b-0a9f8e7d6c5b'
  CLUSTER_ID = '9a8b7c6d-5e4f-4a3b-8c2d-1e0f9a8b7c6d'
  ADAPTER_ID = '3a4b5c6d-7e8f-4091-a2b3-c4d5e6f70819'
  NETWORK_ID = '1a2b3c4d-5e6f-4a7b-8c9d-0e1f2a3b4c5d'
  OTHER_NETWORK_ID = '1b3c5d7e-9f0a-4c2b-8d3e-5f7a9b1c3d5e'
  SUBNET_ID = '2b3c4d5e-6f7a-4b8c-9d0e-1f2a3b4c5d6e'
  OTHER_SUBNET_ID = '2c4d6e8f-0a1b-4c3d-8e5f-7a9b1c3d5e7f'
  SWITCH_ID = '3c4d5e6f-7a8b-4c9d-8e1f-2a3b4c5d6e7f'
  OTHER_SWITCH_ID = '4d5e6f7a-8b9c-4a2b-9c3d-5e6f708192a3'
  PORT_CLASS_ID = '4d5e6f7a-8b9c-4d0e-8f2a-3b4c5d6e7f80'
  OTHER_PORT_CLASS_ID = '4e6f8a0b-9c1d-4e2f-8a4b-5c6d7e8f9012'
  MAC_POOL_ID = '5e6f7a8b-9c0d-4e1f-8a3b-4c5d6e7f8091'
  IPV4_POOL_ID = '6f7a8b9c-0d1e-4f2a-8b4c-5d6e7f8091a2'
  IPV6_POOL_ID = '7a8b9c0d-1e2f-4a3b-8c5d-6e7f8091a2b3'
  MAC = '00:16:d3:cc:00:1a'
  NEW_MAC = '00:16:d3:cc:00:2b'

  MACHINE = {
    id: VM_GUID, scvmm_id: SCVMM_ID, name: 'vm-1', state: :Off, generation: :UEFI, notes: 'old', processor_count: 2,
    memory_startup: 4 * GIB, dynamic_memory_enabled: true, memory_minimum: 2 * GIB, memory_maximum: 8 * GIB,
    highly_available: true, host_cluster_name: 'cluster-1', preferred_owners: %w[node-a node-b], tpm_enabled: false
  }.freeze

  # What the browser sends when nobody touched the form.
  MACHINE_FORM = {
    'foreman_firmware' => 'uefi', 'processor_count' => '2', 'memory_startup' => (4 * GIB).to_s,
    'dynamic_memory_enabled' => 'true', 'memory_minimum' => (2 * GIB).to_s, 'memory_maximum' => (8 * GIB).to_s,
    'highly_available' => 'true', 'preferred_owners' => ['', 'node-a', 'node-b'], 'notes' => 'old',
    'tpm_enabled' => 'false'
  }.freeze

  # field => [the new form value, what SCVMM must receive]
  MACHINE_EDITS = {
    'foreman_firmware' => ['uefi_secure_boot', { secure_boot_enabled: true,
                                                 secure_boot_template: 'MicrosoftUEFICertificateAuthority' }],
    'processor_count' => ['4', { cpu_count: 4 }],
    'memory_startup' => [(6 * GIB).to_s, { memory: 6144 }],
    'dynamic_memory_enabled' => ['false', { dynamic_memory_enabled: false }],
    'memory_minimum' => [GIB.to_s, { memory_minimum: 1024 }],
    'memory_maximum' => [(16 * GIB).to_s, { memory_maximum: 16_384 }],
    'highly_available' => ['false', { highly_available: false }],
    'preferred_owners' => [['', 'node-b', 'node-a'], { preferred_owners: %w[node-b node-a] }],
    'notes' => ['new', { description: 'new' }],
    'tpm_enabled' => ['true', { tpm_enabled: true }]
  }.freeze
  # The browser sends each memory size as a value and a unit, and nothing else.
  # field => [the untouched value in GB, the new one, what SCVMM must receive]
  MEMORY_EDITS = {
    'memory_startup' => ['4', '6', { memory: 6144 }],
    'memory_minimum' => ['2', '1', { memory_minimum: 1024 }],
    'memory_maximum' => ['8', '16', { memory_maximum: 16_384 }]
  }.freeze
  MEMORY_FIELDS = MEMORY_EDITS.keys.flat_map { |field| ["#{field}_value", "#{field}_unit"] }.freeze
  # These two matter to a boot disk build only. An edit never sends them.
  BOOT_DISK_FIELDS = %w[iso_upload_storage bootdisk_mode].freeze

  ADAPTER = {
    id: ADAPTER_ID, vm_network_id: NETWORK_ID, vm_subnet_id: SUBNET_ID, logical_switch_id: SWITCH_ID,
    port_classification_id: PORT_CLASS_ID, mac_address: MAC, mac_address_type: 'Static',
    vlan_enabled: false, vlan_id: 0, ipv4_addresses: [], ipv6_addresses: []
  }.freeze

  ADAPTER_FORM = {
    'identity' => ADAPTER_ID, 'vm_network_id' => NETWORK_ID, 'vm_subnet_id' => SUBNET_ID,
    'logical_switch_id' => SWITCH_ID, 'port_classification_id' => PORT_CLASS_ID, 'mac_address' => '',
    'mac_address_pool_id' => '', 'ipv4_address_type' => '', 'ipv6_address_type' => '', 'vlan_id' => '0'
  }.freeze

  # field => [the new form values, what the adapter row must carry]
  ADAPTER_EDITS = {
    'vm_network_id' => [{ 'vm_network_id' => OTHER_NETWORK_ID, 'vm_subnet_id' => '' },
                        { vm_network: OTHER_NETWORK_ID }],
    'vm_subnet_id' => [{ 'vm_subnet_id' => OTHER_SUBNET_ID }, { vm_subnet: OTHER_SUBNET_ID }],
    'port_classification_id' => [{ 'port_classification_id' => OTHER_PORT_CLASS_ID },
                                 { port_classification: OTHER_PORT_CLASS_ID }],
    'mac_address' => [{ 'mac_address' => NEW_MAC }, { mac_address: NEW_MAC }],
    'mac_address_pool_id' => [{ 'mac_address_pool_id' => MAC_POOL_ID }, { mac_address_pool: MAC_POOL_ID }],
    'ipv4_address_pool_id' => [{ 'ipv4_address_type' => 'Static', 'ipv4_address_pool_id' => IPV4_POOL_ID },
                               { ipv4_address_pool: IPV4_POOL_ID }],
    'ipv6_address_pool_id' => [{ 'ipv6_address_type' => 'Static', 'ipv6_address_pool_id' => IPV6_POOL_ID },
                               { ipv6_address_pool: IPV6_POOL_ID }],
    'vlan_id' => [{ 'vlan_id' => '100' }, { vlan_id: '100', vlans_enabled: true }]
  }.freeze
  # The type selects only open their pool field, and the switch has its own test.
  OTHER_ADAPTER_FIELDS = %w[ipv4_address_type ipv6_address_type logical_switch_id].freeze

  class ScvmmService
    def scvmm?
      true
    end
  end

  def setup
    unless FOREMAN_BOOT || (defined?(Rails) && Rails.application)
      skip 'Needs a booted Foreman (rake test:plugins): these cover the SCVMM edit form.'
    end
    begin
      require 'mocha/minitest'
    rescue LoadError
      skip 'mocha is not available outside the Foreman bundle.'
    end
    @cr = ForemanHyperv::Hyperv.new(name: 'scvmm-cr', url: 'http://vmm.example:5985/wsman', user: 'u', password: 'p')
    @cr.hyperv_management_mode = 'scvmm'
    @fog = TestSupport::ScvmmLifecycleFogDouble.new(
      get_scvmm_vm: { VM_GUID => MACHINE }, set_scvmm_vm: { id: VM_GUID },
      get_scvmm_vm_display_summary: { network_adapters: [ADAPTER] }
    )
    @cr.stubs(:client).returns(@fog)
    fabric.each { |reader, rows| @cr.stubs(reader).returns(rows) }
  end

  def fabric
    {
      scvmm_clusters: [{ id: CLUSTER_ID, name: 'cluster-1' }],
      scvmm_hosts: %w[node-a node-b].map { |name| { id: name, name: name, host_cluster_id: CLUSTER_ID } },
      scvmm_vm_networks: [NETWORK_ID, OTHER_NETWORK_ID].map do |id|
        { id: id, name: id, isolation_type: 'NoIsolation' }
      end,
      scvmm_vm_subnets: [SUBNET_ID, OTHER_SUBNET_ID].map { |id| { id: id, name: id, vm_network_id: NETWORK_ID } },
      scvmm_logical_switches: [SWITCH_ID, OTHER_SWITCH_ID].map { |id| { id: id, name: id } },
      scvmm_port_classifications: [PORT_CLASS_ID, OTHER_PORT_CLASS_ID].map { |id| { id: id, name: id } },
      scvmm_mac_pools: [{ id: MAC_POOL_ID, name: 'mac-pool', available_addresses: 9 }],
      scvmm_ip_pools: [
        { id: IPV4_POOL_ID, name: 'v4', vm_subnet_id: SUBNET_ID, available_addresses: 9, is_ipv6: false },
        { id: IPV6_POOL_ID, name: 'v6', vm_subnet_id: SUBNET_ID, available_addresses: 9, is_ipv6: true }
      ]
    }
  end

  # The side that Foreman compares the form with: what SCVMM says now.
  def current_attributes
    nic = Fog::Hyperv::Compute::NetworkAdapter.new(service: ScvmmService.new, **ADAPTER)
    vm = stub('vm', attributes: MACHINE, hard_drives: [], interfaces: [nic], foreman_firmware_type: 'uefi',
                    tpm_enabled: MACHINE[:tpm_enabled], path: nil, preferred_owners: MACHINE[:preferred_owners],
                    load_display_summary!: true)
    @cr.vm_compute_attributes(vm)
  end

  def adapter_form(changes = {})
    { 'interfaces_attributes' => { '0' => { 'id' => '5', 'registered_mac' => MAC,
                                            'compute_attributes' => ADAPTER_FORM.merge(changes) } } }
  end

  # The fields of one form that a person can change on an existing host. The
  # plugin test tree is deployed apart from the plugin, so the partials are
  # read from the engine root the running app carries.
  def forms_dir
    if defined?(ForemanHyperv::Engine)
      ForemanHyperv::Engine.root.join('app/views/compute_resources_vms/form/hyperv').to_s
    else
      File.expand_path('../../app/views/compute_resources_vms/form/hyperv', __dir__)
    end
  end

  def editable_fields(form)
    src = File.read(File.join(forms_dir, form))
    own = src.scan(/<%=.*?%>/m)
             .reject { |tag| tag.include?('!new_host') || tag.include?('if new_host') }
             .filter_map { |tag| tag[/\bf, :(\w+)/, 1] }
    nested = src.scan(%r{partial:\s*'compute_resources_vms/form/hyperv/(\w+)'})
                .flat_map { |(name)| editable_fields("_#{name}.html.erb") }
    (own + nested).sort
  end

  def test_every_editable_field_has_a_case
    assert_equal([*(MACHINE_EDITS.keys - MEMORY_EDITS.keys), *MEMORY_FIELDS, *BOOT_DISK_FIELDS].sort,
                 editable_fields('_base_scvmm.html.erb'))
    assert_equal([*ADAPTER_EDITS.keys, *OTHER_ADAPTER_FIELDS].sort, editable_fields('_network_scvmm.html.erb'))
  end

  def test_an_untouched_form_changes_nothing
    form = MACHINE_FORM.merge(adapter_form)

    assert_not @cr.update_required?(current_attributes, form), 'Foreman must not see a change'
    @cr.save_vm(VM_GUID, MACHINE_FORM)
    assert_equal 0, @fog.call_count(:set_scvmm_vm)
  end

  def test_an_untouched_form_does_not_diff_a_nil_tpm_value_against_false
    old_attributes = current_attributes.merge(tpm_enabled: nil)
    form = MACHINE_FORM.merge(adapter_form)

    assert_not @cr.update_required?(old_attributes, form),
               'a pre-UR1 nil row and the untouched false form are the same setting'
  end

  MACHINE_EDITS.each do |field, (value, expected)|
    define_method("test_changing_only_#{field}_sends_only_that") do
      form = MACHINE_FORM.merge(field => value)

      assert @cr.update_required?(current_attributes, form), "Foreman must notice a changed #{field}"
      @cr.save_vm(VM_GUID, form)
      assert_equal expected, @fog.last_kwargs(:set_scvmm_vm).except(:id, :scvmm_id)
    end
  end

  def browser_form(changes = {})
    sizes = MEMORY_EDITS.each_with_object({}) do |(field, (untouched, _new, _expected)), form|
      form["#{field}_value"] = untouched
      form["#{field}_unit"] = 'GB'
    end
    MACHINE_FORM.except(*MEMORY_EDITS.keys).merge(sizes, changes)
  end

  def test_untouched_memory_sizes_change_nothing
    assert_not @cr.update_required?(current_attributes, browser_form.merge(adapter_form)),
               'Foreman must not see a change'
    @cr.save_vm(VM_GUID, browser_form)
    assert_equal 0, @fog.call_count(:set_scvmm_vm)
  end

  MEMORY_EDITS.each do |field, (_untouched, value, expected)|
    define_method("test_a_new_#{field}_value_sends_only_that") do
      form = browser_form("#{field}_value" => value)

      assert @cr.update_required?(current_attributes, form), "Foreman must notice a changed #{field}"
      @cr.save_vm(VM_GUID, form)
      assert_equal expected, @fog.last_kwargs(:set_scvmm_vm).except(:id, :scvmm_id)
    end

    define_method("test_the_same_#{field}_in_mb_changes_nothing") do
      megabytes = (MACHINE.fetch(field.to_sym) / 1024 / 1024).to_s
      form = browser_form("#{field}_value" => megabytes, "#{field}_unit" => 'MB')

      assert_not @cr.update_required?(current_attributes, form.merge(adapter_form))
    end
  end

  ADAPTER_EDITS.each do |field, (changes, expected)|
    define_method("test_changing_only_the_adapter_#{field}_sends_it") do
      form = adapter_form(changes)

      assert @cr.update_required?(current_attributes, form), "Foreman must notice a changed #{field}"
      @cr.save_vm(VM_GUID, form)
      row = @fog.last_kwargs(:edit_scvmm_vm_devices)[:network_adapters].first
      assert_equal ADAPTER_ID, row[:network_adapter_id]
      assert_equal expected, row.slice(*expected.keys)
      others = %i[mac_address mac_address_pool ipv4_address_pool ipv6_address_pool vlan_id vlans_enabled]
      extra = (others - expected.keys) & row.keys
      assert_empty extra, 'an untouched setting was sent as well'
    end
  end

  def test_a_changed_logical_switch_is_noticed_and_refused
    form = adapter_form('logical_switch_id' => OTHER_SWITCH_ID)

    assert @cr.update_required?(current_attributes, form)
    assert_raises(ForemanHyperv::OperationRefused) { @cr.save_vm(VM_GUID, form) }
    assert_equal 0, @fog.call_count(:edit_scvmm_vm_devices)
  end
end
