# frozen_string_literal: true

require 'test_helper'
require 'active_support/test_case'

# Which disk FILES a destroy may delete (N5, review P3). Attribution is four
# layouts and nothing else: inside the attributed machine folder (at any
# depth — the default `Virtual Hard Disks\` lives there), directly under a
# root the hypervisor named, or in a folder NAMED FOR THE MACHINE directly
# under such a root (the stand-alone `<hard-disk root>\<name>\` default that
# orphaned its disks when the file rule refused it). Everything else keeps
# its file, and a disk whose sharing state is not proven absent keeps it even
# in a permitted folder.
ENV['RAILS_ENV'] = 'test'
unless defined?(FOREMAN_BOOT)
  FOREMAN_BOOT = [
    File.expand_path('../../config/environment.rb', __dir__),
    File.expand_path('../../../config/environment.rb', __dir__),
    File.expand_path('../../../../config/environment.rb', __dir__)
  ].find { |path| File.exist?(path) }
end
require FOREMAN_BOOT if FOREMAN_BOOT && !(defined?(Rails) && Rails.application)

class HypervDestroyContainmentTest < ActiveSupport::TestCase
  alias assert_not refute

  ROOTS = ['C:\\VMs', 'C:\\VHDs'].freeze

  def setup
    unless FOREMAN_BOOT || (defined?(Rails) && Rails.application)
      skip 'Needs a booted Foreman (rake test:plugins): these cover model-level delete attribution.'
    end
    begin
      require 'mocha/minitest'
    rescue LoadError
      skip 'mocha is not available outside the Foreman test bundle.'
    end
  end

  Hdd = Struct.new(:path, :support_persistent_reservations)

  def build_cr(vm_path: 'C:\\VMs\\leah')
    cr = ForemanHyperv::Hyperv.new(name: 'lab-cr', url: 'http://hv.example:5985/wsman', user: 'u', password: 'p')
    cr.stubs(:storage_roots).returns(ROOTS)
    vm = stub('vm', name: 'leah', path: vm_path)
    [cr, vm]
  end

  def allowed?(cr, vm, path, shared: false)
    cr.send(:drive_deletion_allowed?, vm, Hdd.new(path, shared))
  end

  def test_the_machine_folder_and_any_depth_inside_it_license_the_delete
    cr, vm = build_cr

    assert allowed?(cr, vm, 'C:\\VMs\\leah\\disk.vhdx'), 'directly in the attributed folder'
    assert allowed?(cr, vm, 'C:\\VMs\\leah\\Virtual Hard Disks\\disk.vhdx'),
                   'the default subfolder — the folder recursion was already taking it'
    assert allowed?(cr, vm, 'C:\\VMs\\leah\\a\\b\\disk.vhdx'), 'containment is by path level, any depth'
  end

  def test_a_disk_folder_named_for_the_machine_under_a_root_licenses_the_delete
    cr, vm = build_cr

    assert allowed?(cr, vm, 'C:\\VHDs\\leah\\disk.vhdx'),
                   'the stand-alone default layout — the orphan N5 was'
    assert allowed?(cr, vm, 'C:\\VMs\\LEAH\\disk.vhdx'), 'the folder name matches case-insensitively'
  end

  def test_a_disk_directly_under_a_named_root_licenses_the_delete
    cr, vm = build_cr

    assert allowed?(cr, vm, 'C:\\VHDs\\disk.vhdx'), 'a root child, as it always was'
  end

  def test_everything_else_keeps_its_file
    cr, vm = build_cr

    assert_not allowed?(cr, vm, 'C:\\VHDs\\other-vm\\disk.vhdx'), 'a folder named for a different machine'
    assert_not allowed?(cr, vm, 'C:\\VHDs\\leah\\deep\\disk.vhdx'),
                       'the machine-named arm is a direct child of the root, not a walk'
    assert_not allowed?(cr, vm, 'C:\\VMs\\leah-backup\\disk.vhdx'), 'a sibling that spells itself alike'
    assert_not allowed?(cr, vm, 'D:\\data\\leah\\disk.vhdx'), 'under no root the hypervisor named'
    assert_not allowed?(cr, vm, 'C:\\VMs\\..\\Windows\\disk.vhdx'), 'traversal'
    assert_not allowed?(cr, vm, 'C:\\VHDs\\LEAH~1\\disk.vhdx'), 'an 8.3 short name aliases any long name'
    assert_not allowed?(cr, vm, ''), 'no path is no attribution'
  end

  def test_a_disk_with_unproven_sharing_keeps_its_file_even_in_a_permitted_folder
    cr, vm = build_cr

    assert_not allowed?(cr, vm, 'C:\\VHDs\\leah\\disk.vhdx', shared: true)
    assert_not allowed?(cr, vm, 'C:\\VHDs\\leah\\disk.vhdx', shared: nil),
                       'only a proven-absent reservations state licenses the delete'
  end

  def test_no_attributable_roots_means_no_file_deletes_at_all
    cr = ForemanHyperv::Hyperv.new(name: 'lab-cr', url: 'http://hv.example:5985/wsman', user: 'u', password: 'p')
    cr.stubs(:storage_roots).returns([])
    vm = stub('vm', name: 'leah', path: 'C:\\VMs\\leah')

    assert_not cr.send(:drive_deletion_allowed?, vm, Hdd.new('C:\\VMs\\leah\\disk.vhdx', false)),
               'a hypervisor that named no roots licenses nothing'
  end

  def test_a_folder_inside_is_matched_by_level_not_by_spelling
    cr, = build_cr

    refute cr.send(:folder_holds?, 'C:\\VMs\\leah', 'C:\\VMs\\leah'), 'a folder does not contain itself'
    refute cr.send(:folder_holds?, 'C:\\VMs\\leah', 'C:\\VMs\\leah-backup'), 'the alike sibling'
    refute cr.send(:folder_holds?, '', 'C:\\VMs\\leah'), 'no folder contains'
    assert cr.send(:folder_holds?, 'C:\\VMs\\leah', 'C:\\VMs\\leah\\Virtual Hard Disks')
  end
end
