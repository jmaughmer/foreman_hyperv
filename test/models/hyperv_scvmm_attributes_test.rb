# frozen_string_literal: true

require 'test_helper'
require 'active_support/test_case'

# The SCVMM round-trip through the two fog_extensions models: an SCVMM
# adapter's compute_attributes carries its fabric identity so the edit form
# and core's change-detect compare the same rows the submission carries
# (update_required? sees an SCVMM NIC change), and the server's
# compute_attributes carries the SCVMM identity keys. The direct-mode machine
# answers none of the SCVMM keys — the compact keeps those answers exactly as
# they were before the SCVMM surface existed.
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

class HypervScvmmAttributesTest < ActiveSupport::TestCase
  alias assert_not refute

  ADAPTER_ID = '3a4b5c6d-7e8f-4091-a2b3-c4d5e6f70819'
  VM_GUID = '6cc7ff7b-2d34-4b52-8f97-5f0fef77e04e'
  SCVMM_ID = '0f9e8d7c-6b5a-4938-2c1b-0a9f8e7d6c5b'
  CLOUD_ID = 'a1b2c3d4-e5f6-4a7b-8c9d-0e1f2a3b4c5d'
  NETWORK_ID = '1a2b3c4d-5e6f-4a7b-8c9d-0e1f2a3b4c5d'
  OTHER_NETWORK_ID = '1b3c5d7e-9f0a-4c2b-1d3e-5f7a9b1c3d5e'
  SUBNET_ID = '2b3c4d5e-6f7a-4b8c-9d0e-1f2a3b4c5d6e'
  SWITCH_ID = '3c4d5e6f-7a8b-4c9d-0e1f-2a3b4c5d6e7f'
  PORT_CLASS_ID = '4d5e6f7a-8b9c-4d0e-1f2a-3b4c5d6e7f80'
  MAC_POOL_ID = '5e6f7a8b-9c0d-4e1f-2a3b-4c5d6e7f8091'
  IP_POOL_ID = '6f7a8b9c-0d1e-4f2a-3b4c-5d6e7f8091a2'

  def setup
    return if FOREMAN_BOOT || (defined?(Rails) && Rails.application)

    skip 'Needs a booted Foreman (rake test:plugins): these cover the SCVMM round-trips.'
  end

  # The persisted adapter's VLAN setting reads through the service; the
  # round-trip pins the attribute shape, so the read answers empty.
  class FakeVlanService
    def get_vm_network_adapter_vlan(*)
      {}
    end
  end

  def scvmm_nic
    Fog::Hyperv::Compute::NetworkAdapter.new(
      service: FakeVlanService.new, vm_id: VM_GUID, id: ADAPTER_ID,
      vm_network_id: NETWORK_ID, vm_network_name: 'net-1',
      vm_subnet_id: SUBNET_ID, vm_subnet_name: 'subnet-1',
      logical_switch_id: SWITCH_ID, logical_switch_name: 'switch-1',
      port_classification_id: PORT_CLASS_ID, port_classification_name: 'pc-1',
      mac_address_type: 'Static', mac_address_pool_id: MAC_POOL_ID,
      ipv4_address_type: 'Static', ipv4_address_pool_id: IP_POOL_ID,
      vlan_enabled: true, vlan_id: 100
    )
  end

  def test_an_scvmm_adapter_round_trips_its_fabric_identity
    attrs = scvmm_nic.compute_attributes

    assert_equal NETWORK_ID, attrs[:vm_network_id]
    assert_equal 'net-1', attrs[:vm_network_name]
    assert_equal SUBNET_ID, attrs[:vm_subnet_id]
    assert_equal SWITCH_ID, attrs[:logical_switch_id]
    assert_equal PORT_CLASS_ID, attrs[:port_classification_id]
    assert_equal 'Static', attrs[:mac_address_type]
    assert_equal MAC_POOL_ID, attrs[:mac_address_pool_id]
    assert_equal IP_POOL_ID, attrs[:ipv4_address_pool_id]
    assert_equal true, attrs[:vlan_enabled]
    assert_equal 100, attrs[:vlan_id]
    assert_equal ADAPTER_ID, attrs[:id]
  end

  def test_a_direct_adapter_answers_no_scvmm_keys
    direct = Fog::Hyperv::Compute::NetworkAdapter.new(service: FakeVlanService.new, vm_id: VM_GUID,
                                                      id: ADAPTER_ID, switch_id: SWITCH_ID)
    attrs = direct.compute_attributes

    assert_equal SWITCH_ID, attrs[:switch_id]
    %i[vm_network_id vm_subnet_id logical_switch_id port_classification_id
       mac_address_type mac_address_pool_id ipv4_address_pool_id vlan_enabled vlan_id].each do |key|
      assert_not attrs.key?(key), "the direct adapter's answer grew a #{key}"
    end
  end

  def test_update_required_sees_an_scvmm_nic_change
    cr = ForemanHyperv::Hyperv.new(name: 'scvmm-cr', url: 'http://vmm.example:5985/wsman',
                                   user: 'u', password: 'p')
    # The row carries the Foreman NIC id: an existing row without one reads
    # as a new interface, and the change-detect never reaches the diff.
    old_nic = { id: '5', compute_attributes: { 'vm_network_id' => NETWORK_ID } }
    new_nic = { id: '5', compute_attributes: { 'vm_network_id' => OTHER_NETWORK_ID } }
    old = { 'interfaces_attributes' => { '0' => old_nic } }
    changed = { 'interfaces_attributes' => { '0' => new_nic } }
    assert cr.update_required?(old, changed)
    assert_not cr.update_required?(old, old.merge('interfaces_attributes' => old['interfaces_attributes'].dup))
  end

  def test_an_scvmm_server_round_trips_its_identity
    server = Fog::Hyperv::Compute::Server.new(
      name: 'vm-1', computer_name: 'node1.example.com', generation: :UEFI,
      memory_startup: 2 * 1024 * 1024 * 1024, processor_count: 2, notes: 'lab',
      scvmm_id: SCVMM_ID, cloud_id: CLOUD_ID, cloud_name: 'cloud-1',
      host_group_id: '8b9c0d1e-2f3a-4b4c-5d6e-7f8091a2b3c4',
      host_cluster_name: 'cluster-1', scvmm_job_id: '2f3a4b5c-6d7e-4f80-91a2-b3c4d5e6f708',
      scvmm_status: 'Completed'
    )
    attrs = server.compute_attributes

    assert_equal 'vm-1', attrs[:name]
    assert_equal SCVMM_ID, attrs[:scvmm_id]
    assert_equal CLOUD_ID, attrs[:cloud_id]
    assert_equal 'cloud-1', attrs[:cloud_name]
    assert_equal 'cluster-1', attrs[:host_cluster_name]
    assert_equal 'Completed', attrs[:scvmm_status]
  end

  def test_a_direct_server_answers_no_scvmm_keys
    attrs = Fog::Hyperv::Compute::Server.new(name: 'vm-1').compute_attributes

    assert_equal 'vm-1', attrs[:name]
    %i[scvmm_id cloud_id cloud_name host_group_id host_cluster_name scvmm_job_id scvmm_status].each do |key|
      assert_not attrs.key?(key), "the direct server's answer grew a #{key}"
    end
  end
end
