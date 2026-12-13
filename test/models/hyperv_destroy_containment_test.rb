# frozen_string_literal: true

require 'test_helper'
require 'active_support/test_case'

# Which disk FILES a destroy may delete. Attribution is four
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

  def build_cr(vm_path: 'C:\\VMs\\machine')
    cr = ForemanHyperv::Hyperv.new(name: 'test-cr', url: 'http://hv.example:5985/wsman', user: 'u', password: 'p')
    cr.stubs(:storage_roots).returns(ROOTS)
    vm = stub('vm', name: 'machine', path: vm_path)
    [cr, vm]
  end

  def allowed?(resource, vm, path, shared: false)
    resource.send(:drive_deletion_allowed?, vm, Hdd.new(path, shared))
  end

  def test_the_machine_folder_and_any_depth_inside_it_license_the_delete
    cr, vm = build_cr

    assert allowed?(cr, vm, 'C:\\VMs\\machine\\disk.vhdx'), 'directly in the attributed folder'
    assert allowed?(cr, vm, 'C:\\VMs\\machine\\Virtual Hard Disks\\disk.vhdx'),
           'the default subfolder — the folder recursion was already taking it'
    assert allowed?(cr, vm, 'C:\\VMs\\machine\\a\\b\\disk.vhdx'), 'containment is by path level, any depth'
  end

  def test_a_disk_folder_named_for_the_machine_under_a_root_licenses_the_delete
    cr, vm = build_cr

    assert allowed?(cr, vm, 'C:\\VHDs\\machine\\disk.vhdx'),
           'the stand-alone default layout this rule exists to catch'
    assert allowed?(cr, vm, 'C:\\VMs\\MACHINE\\disk.vhdx'), 'the folder name matches case-insensitively'
  end

  def test_a_disk_directly_under_a_named_root_licenses_the_delete
    cr, vm = build_cr

    assert allowed?(cr, vm, 'C:\\VHDs\\disk.vhdx'), 'a root child, as it always was'
  end

  def test_everything_else_keeps_its_file
    cr, vm = build_cr

    assert_not allowed?(cr, vm, 'C:\\VHDs\\other-vm\\disk.vhdx'), 'a folder named for a different machine'
    assert_not allowed?(cr, vm, 'C:\\VHDs\\machine\\deep\\disk.vhdx'),
               'the machine-named arm is a direct child of the root, not a walk'
    assert_not allowed?(cr, vm, 'C:\\VMs\\machine-backup\\disk.vhdx'), 'a sibling that spells itself alike'
    assert_not allowed?(cr, vm, 'D:\\data\\machine\\disk.vhdx'), 'under no root the hypervisor named'
    assert_not allowed?(cr, vm, 'C:\\VMs\\..\\Windows\\disk.vhdx'), 'traversal'
    assert_not allowed?(cr, vm, 'C:\\VHDs\\MACHINE~1\\disk.vhdx'), 'an 8.3 short name aliases any long name'
    assert_not allowed?(cr, vm, ''), 'no path is no attribution'
  end

  def test_a_disk_with_unproven_sharing_keeps_its_file_even_in_a_permitted_folder
    cr, vm = build_cr

    assert_not allowed?(cr, vm, 'C:\\VHDs\\machine\\disk.vhdx', shared: true)
    assert_not allowed?(cr, vm, 'C:\\VHDs\\machine\\disk.vhdx', shared: nil),
               'only a proven-absent reservations state licenses the delete'
  end

  def test_no_attributable_roots_means_no_file_deletes_at_all
    cr = ForemanHyperv::Hyperv.new(name: 'test-cr', url: 'http://hv.example:5985/wsman', user: 'u', password: 'p')
    cr.stubs(:storage_roots).returns([])
    vm = stub('vm', name: 'machine', path: 'C:\\VMs\\machine')

    assert_not cr.send(:drive_deletion_allowed?, vm, Hdd.new('C:\\VMs\\machine\\disk.vhdx', false)),
               'a hypervisor that named no roots licenses nothing'
  end

  def test_a_folder_inside_is_matched_by_level_not_by_spelling
    cr, = build_cr

    assert_not cr.send(:folder_holds?, 'C:\\VMs\\machine', 'C:\\VMs\\machine'), 'a folder does not contain itself'
    assert_not cr.send(:folder_holds?, 'C:\\VMs\\machine', 'C:\\VMs\\machine-backup'), 'the alike sibling'
    assert_not cr.send(:folder_holds?, '', 'C:\\VMs\\machine'), 'no folder contains'
    assert cr.send(:folder_holds?, 'C:\\VMs\\machine', 'C:\\VMs\\machine\\Virtual Hard Disks')
  end

  # --- finding 41: the name gate, the bare-filename bypass, and UNC fidelity ----

  def test_a_hostile_name_never_reaches_the_character_class_unbounded
    cr, = build_cr
    # The old alternation let every space match two ways: 10,000 spaces followed
    # by an invalid character backtracked exponentially. The length bound runs
    # first and the class is single, so the answer is linear-time — this must
    # complete in single-digit milliseconds, not never. The second name stays
    # under the length bound, so it proves the character class itself is linear.
    long_hostile = Struct.new(:name, :path).new("#{' ' * 10_000}:", 'C:\\VMs\\machine')
    short_hostile = Struct.new(:name, :path).new("#{' ' * 250}:", 'C:\\VMs\\machine')

    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    assert_nil cr.send(:folder_deletion_path, long_hostile), 'the invalid name is not a folder a read could tie back'
    assert_nil cr.send(:folder_deletion_path, short_hostile), 'under the bound, the single class still refuses it'
    elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started
    assert elapsed < 0.01, "the hostile names must not backtrack (#{(elapsed * 1000).round(1)} ms)"
  end

  def test_a_bare_filename_with_no_machine_folder_licenses_nothing
    cr, vm = build_cr

    # The bypass: a bare hdd.path has an EMPTY parent, and an empty machine_folder
    # casecmp-equalled empty, which used to license the delete. An empty parent
    # is not attribution, full stop.
    assert_not cr.send(:drive_deletion_allowed?, vm, Hdd.new('disk.vhdx', false), machine_folder: nil),
               'a bare filename with no machine folder is unrooted, not attributed'
    assert_not cr.send(:drive_deletion_allowed?, vm, Hdd.new('disk.vhdx', false)),
               'and the default walk refuses it too'
  end

  def test_a_unc_path_keeps_its_leading_pair_and_matches_its_unc_root
    cr = ForemanHyperv::Hyperv.new(name: 'test-cr', url: 'http://hv.example:5985/wsman', user: 'u', password: 'p')
    cr.stubs(:storage_roots).returns(['\\\\fileserver\\share'])
    vm = stub('vm', name: 'vm1', path: '\\\\fileserver\\share\\vm1')

    assert_equal '\\\\fileserver\\share\\vm1\\disk.vhdx',
                 cr.send(:normalize_windows_path, '\\\\fileserver\\share\\vm1\\disk.vhdx'),
                 'the leading UNC pair is the path identity, not a repeated separator'
    assert_equal('\\\\fileserver\\share\\vm1', cr.send(:folder_deletion_path, vm),
                 'the UNC machine folder survives the walk: root matches, name matches, path kept')
    assert allowed?(cr, vm, '\\\\fileserver\\share\\vm1\\disk.vhdx'),
           'a disk in the UNC machine folder deletes as any other'
  end

  def test_a_drive_root_keeps_its_trailing_separator
    cr = ForemanHyperv::Hyperv.new(name: 'test-cr', url: 'http://hv.example:5985/wsman', user: 'u', password: 'p')

    assert_equal 'D:\\', cr.send(:normalize_windows_path, 'D:/'),
                 'the slash form answers the backslash drive root'
    assert_equal 'D:\\', cr.send(:normalize_windows_path, 'D:\\'),
                 "a drive root never truncates into the bare drive — 'D:' names the current directory on it"
    assert_equal 'C:\\VMs', cr.send(:normalize_windows_path, 'C:\\VMs\\'),
                 'an ordinary trailing separator still drops'
  end
end
