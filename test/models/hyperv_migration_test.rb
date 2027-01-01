# frozen_string_literal: true

require 'test_helper'
require 'active_support/test_case'

ENV['RAILS_ENV'] = 'test'
unless defined?(FOREMAN_BOOT)
  FOREMAN_BOOT = [
    File.expand_path('../../config/environment.rb', __dir__),
    File.expand_path('../../../config/environment.rb', __dir__),
    File.expand_path('../../../../config/environment.rb', __dir__)
  ].find { |path| File.exist?(path) }
end
require FOREMAN_BOOT if FOREMAN_BOOT && !(defined?(Rails) && Rails.application)

class HypervMigrationTest < ActiveSupport::TestCase
  VM_ID = '94f8b7b0-2a1d-4a1d-9f2e-6c0f1d2e3a4b'
  SCVMM_ID = 'aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee'

  class ClientDouble
    attr_reader :calls

    def initialize
      @calls = []
    end

    def move_vm(**kwargs)
      @calls << [:move_vm, kwargs]
    end

    def move_scvmm_vm(**kwargs)
      @calls << [:move_scvmm_vm, kwargs]
    end

    def set_vm_dvd_drive(id:, path:, computer_name:)
      @calls << [:set_vm_dvd_drive, { id: id, path: path, computer_name: computer_name }]
    end

    def eject_vm_dvd_drive(id:, computer_name:)
      @calls << [:eject_vm_dvd_drive, { id: id, computer_name: computer_name }]
    end
  end

  def build_cr(mode: 'direct')
    cr = ForemanHyperv::Hyperv.new(name: 'test-cr', url: 'http://node1.example.com:5985/wsman',
                                   user: 'u', password: 'p')
    cr.hyperv_management_mode = mode
    cr
  end

  def vm(host: 'NODE1', scvmm_id: nil)
    stub('vm', id: VM_ID, computer_name: host, scvmm_id: scvmm_id, name: 'web1')
  end

  def test_direct_clustered_migration
    cr = build_cr
    client = ClientDouble.new
    machine = vm
    cr.stubs(:find_vm_for_change).returns(machine)
    cr.stubs(:client_for_node).with('NODE1').returns(client)
    cr.stubs(:cluster_endpoint?).returns(true)
    cr.expects(:drop_cluster_route).with(VM_ID)

    assert_same machine, cr.migrate_vm(VM_ID, destination_host: 'NODE2')
    assert_equal [[:move_vm, { id: VM_ID, destination_host: 'NODE2', computer_name: 'NODE1',
                               clustered: true }]], client.calls
  end

  def test_direct_standalone_migration
    cr = build_cr
    client = ClientDouble.new
    cr.stubs(:find_vm_for_change).returns(vm)
    cr.stubs(:client_for_node).returns(client)
    cr.stubs(:cluster_endpoint?).returns(false)
    cr.stubs(:drop_cluster_route)

    cr.migrate_vm(VM_ID, destination_host: 'NODE2')

    assert_equal false, client.calls.first[1][:clustered]
  end

  def test_scvmm_migration
    cr = build_cr(mode: 'scvmm')
    client = ClientDouble.new
    cr.stubs(:client).returns(client)
    cr.stubs(:find_vm_for_change).returns(vm(scvmm_id: SCVMM_ID))
    cr.expects(:drop_cluster_route).with(VM_ID)

    cr.migrate_vm(VM_ID, destination_host: 'NODE2', path: 'C:\\ClusterStorage\\Volume1')

    assert_equal [[:move_scvmm_vm, { id: VM_ID, destination_host: 'NODE2',
                                     path: 'C:\\ClusterStorage\\Volume1', scvmm_id: SCVMM_ID }]], client.calls
  end

  def test_same_host_and_blank_host_are_refused_before_the_wire
    cr = build_cr
    cr.stubs(:find_vm_for_change).returns(vm)

    same = assert_raises(ForemanHyperv::OperationRefused) do
      cr.migrate_vm(VM_ID, destination_host: 'node1')
    end
    blank = assert_raises(ForemanHyperv::OperationRefused) do
      cr.migrate_vm(VM_ID, destination_host: ' ')
    end

    assert_includes same.message, 'The virtual machine is already on that host.'
    assert_includes blank.message, 'A destination host is required for migration.'
  end

  def test_migration_targets_are_sorted_filtered_and_case_insensitive
    cr = build_cr
    cr.stubs(:cluster_node_names).returns(['NODE3', '', 'node1', 'NODE2'])

    assert_equal %w[NODE2 NODE3], cr.migration_target_hosts(vm)
  end

  def test_scvmm_targets_and_target_read_failure
    cr = build_cr(mode: 'scvmm')
    cr.stubs(:scvmm_hosts).returns([{ name: 'NODE2' }, { name: 'node1' }, {}])
    assert_equal ['NODE2'], cr.migration_target_hosts(vm)

    cr.stubs(:scvmm_hosts).raises(StandardError, 'fabric unavailable')
    assert_empty cr.migration_target_hosts(vm)
  end

  def test_attach_vm_iso
    cr = build_cr
    client = ClientDouble.new
    machine = vm
    cr.stubs(:find_vm_for_change).returns(machine)
    cr.stubs(:client_for_node).with('NODE1').returns(client)

    assert_same machine, cr.attach_vm_iso(VM_ID, 'C:\\ISO\\drivers.ISO')
    assert_equal [[:set_vm_dvd_drive, { id: VM_ID, path: 'C:\\ISO\\drivers.ISO', computer_name: 'NODE1' }]],
                 client.calls
  end

  def test_existing_fog_dvd_signatures_are_supported
    client = Object.new
    calls = []
    client.define_singleton_method(:attach_vm_boot_dvd) { |**kwargs| calls << [:attach, kwargs] }
    client.define_singleton_method(:eject_vm_dvd_drive) do |id:, vm_id:, computer_name:|
      calls << [:eject, id, vm_id, computer_name]
    end
    cr = build_cr
    cr.stubs(:find_vm_for_change).returns(vm)
    cr.stubs(:client_for_node).returns(client)

    cr.attach_vm_iso(VM_ID, 'C:\\ISO\\drivers.iso')
    cr.eject_vm_iso(VM_ID)

    assert_equal [[:attach, { vm_id: VM_ID, path: 'C:\\ISO\\drivers.iso', computer_name: 'NODE1' }],
                  [:eject, VM_ID, VM_ID, 'NODE1']], calls
  end

  def test_invalid_iso_paths_and_scvmm_are_refused
    cr = build_cr
    cr.stubs(:find_vm_for_change).returns(vm)

    invalid_paths = [nil, '', 'C:\\ISO\\drivers.vhdx', 'C:\\ISO\\..\\drivers.iso',
                     'C:/ISO/drivers.iso', "C:\\ISO\\drivers\n.iso"]
    invalid_paths.each do |path|
      assert_raises(ForemanHyperv::OperationRefused) { cr.attach_vm_iso(VM_ID, path) }
    end

    scvmm = build_cr(mode: 'scvmm')
    error = assert_raises(ForemanHyperv::OperationRefused) do
      scvmm.attach_vm_iso(VM_ID, 'C:\\ISO\\drivers.iso')
    end
    assert_includes error.message, 'DVD ISO media changes are supported in direct Hyper-V mode.'
  end

  def test_eject_vm_iso
    cr = build_cr
    client = ClientDouble.new
    cr.stubs(:find_vm_for_change).returns(vm)
    cr.stubs(:client_for_node).with('NODE1').returns(client)

    cr.eject_vm_iso(VM_ID)

    assert_equal [[:eject_vm_dvd_drive, { id: VM_ID, computer_name: 'NODE1' }]], client.calls
  end

  def test_uuid_validation
    cr = build_cr

    assert_raises(ForemanHyperv::UnsafeIdentifier) { cr.migrate_vm('not-a-guid', destination_host: 'NODE2') }
    assert_raises(ForemanHyperv::UnsafeIdentifier) { cr.attach_vm_iso('not-a-guid', 'C:\\ISO\\drivers.iso') }
    assert_raises(ForemanHyperv::UnsafeIdentifier) { cr.eject_vm_iso('not-a-guid') }
  end

  def test_vm_migrate_action_delegates_to_migrate_vm
    skip 'Needs a booted Foreman (rake test:plugins)' unless FOREMAN_BOOT || (defined?(Rails) && Rails.application)
    assert ForemanHyperv.const_defined?(:VMMigrate)

    calls = []
    resource = Object.new
    resource.define_singleton_method(:migrate_vm) do |uuid, destination_host:, path:|
      calls << [uuid, destination_host, path]
    end
    ::ComputeResource.stubs(:find).with(7).returns(resource)
    action = ForemanHyperv::VMMigrate.allocate
    action.stubs(:input).returns(compute_resource_id: 7, vm_uuid: VM_ID,
                                 destination_host: 'NODE2', placement_path: nil)

    action.run

    assert_equal [[VM_ID, 'NODE2', nil]], calls
  end
end
