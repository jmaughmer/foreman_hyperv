# frozen_string_literal: true

require 'test_helper'

# One module chooses between direct Hyper-V and SCVMM. The include order can only matter when two
# modules define the same method, so that is what the first test refuses.
class HypervModeDispatchTest < ActiveSupport::TestCase
  ROUTES = {
    connection_error: [%i[direct_connection_error scvmm_connection_error], []],
    vms: [%i[direct_vms scvmm_vms], [{}]],
    new_vm: [%i[direct_new_vm scvmm_preview_vm], [{}]],
    create_vm: [%i[direct_create_vm scvmm_create_vm], [{}]],
    save_vm: [%i[direct_save_vm scvmm_save_vm], ['id', {}]],
    destroy_vm: [%i[direct_destroy_vm scvmm_destroy_vm], ['id']],
    find_vm_by_uuid: [%i[direct_find_vm_by_uuid scvmm_find_vm_by_uuid], ['id']],
    find_real_vm_by_uuid: [%i[direct_find_real_vm_by_uuid scvmm_find_vm_row], ['id']],
    find_vm_for_change: [%i[direct_find_vm_for_change scvmm_find_vm_row], ['id']],
    available_clusters: [%i[direct_available_clusters scvmm_available_clusters], []],
    available_networks: [%i[direct_available_networks scvmm_available_networks], []],
    available_storage_domains: [%i[direct_available_storage_domains scvmm_available_storage_domains], []],
    storage_domain: [%i[direct_storage_domain scvmm_storage_domain], ['name']],
    bootdisk_ride_check!: [%i[direct_bootdisk_ride_check! scvmm_bootdisk_ride_check!], ['id']],
    bootdisk_wait_state: [%i[direct_bootdisk_wait_state scvmm_bootdisk_wait_state], ['key', 'token', nil]],
    bootdisk_storage_choices: [%i[direct_bootdisk_storage_choices scvmm_bootdisk_storage_choices], []],
    storage_roots: [%i[direct_storage_roots scvmm_storage_roots], []],
    bootdisk_node_client: [%i[direct_bootdisk_node_client client_for_node], [nil]],
    bootdisk_placement_root!: [%i[direct_bootdisk_placement_root! scvmm_hosting_root!], [nil, 'step', 'phase', []]]
  }.freeze
  # Hyper-V has no resource pools, so both modes answer the same empty list.
  SAME_IN_BOTH_MODES = %i[available_resource_pools].freeze

  def resource(mode)
    ForemanHyperv::Hyperv.new(name: 'test-cr', hyperv_management_mode: mode)
  end

  test 'no two modules of the resource define the same method' do
    owners = Hash.new { |hash, name| hash[name] = [] }
    modules = ForemanHyperv::Hyperv.ancestors.select { |mod| mod.name.to_s.start_with?('ForemanHyperv::') }
    # Rails keeps the methods of the columns in a module of its own.
    modules.reject { |mod| mod.name.end_with?('::GeneratedAttributeMethods') }.each do |mod|
      (mod.instance_methods(false) + mod.private_instance_methods(false)).each { |name| owners[name] << mod.name }
    end

    assert_empty(owners.select { |_name, modules| modules.size > 1 })
  end

  test 'every method of the dispatch is covered here' do
    dispatch = ForemanHyperv::ModeDispatch

    assert_equal (dispatch.instance_methods(false) + dispatch.private_instance_methods(false)).sort,
                 (ROUTES.keys + SAME_IN_BOTH_MODES).sort
  end

  ROUTES.each do |name, (targets, args)|
    { 'direct' => 0, 'scvmm' => 1 }.each do |mode, index|
      test "#{name} in #{mode} mode calls #{targets[index]}" do
        compute = resource(mode)
        compute.stubs(:reading_node).returns('node')
        compute.stubs(:invalidate_power_window)
        compute.expects(targets[index]).returns(:answer)
        compute.expects(targets[1 - index]).never

        assert_equal :answer, compute.send(name, *args)
      end
    end
  end

  test 'bootdisk ride check forwards the job identity to SCVMM' do
    compute = resource('scvmm')
    compute.expects(:scvmm_bootdisk_ride_check!).with('id', job_id: 'job-1').returns(:answer)
    compute.expects(:direct_bootdisk_ride_check!).never

    assert_equal :answer, compute.bootdisk_ride_check!('id', job_id: 'job-1')
  end

  test 'bootdisk ride check accepts the job identity in direct mode' do
    compute = resource('direct')
    compute.expects(:direct_bootdisk_ride_check!).with('id').returns(:answer)
    compute.expects(:scvmm_bootdisk_ride_check!).never

    assert_equal :answer, compute.bootdisk_ride_check!('id', job_id: 'job-1')
  end
end
