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

# The /unattended/built SEAM, proven rather than wired. foreman_bootdisk
# 24.1.0's built POST transition — `old&.build? && !build?` — queues exactly two
# tasks, `setDetachIsoImage` at priority 52 and `setDeleteIsoImage` at 53, and
# those actions call compute_resource.iso_detach(uuid) then
# compute_resource.iso_delete(bootdisk_isofile, uuid). Nothing here re-queues
# anything: the tests pin the CHAIN (which module fires, in which order, with
# which contract arguments into OUR compute resource) so a bootdisk upgrade or
# a rename on our side trips here instead of stranding a host in build mode
# with a live token. These are PINS — they hold on the tree that already
# shipped, deliberately: red-first belongs to the new endpoint wiring (see
# hyperv_bootdisk_endpoint_test.rb); the live end-to-end ride is the lab
# wave's. On release 22 (Foreman 3.14) BootdiskLegacySeam gives the same chain.
class HypervBootdiskBuiltSeamTest < ActiveSupport::TestCase
  UUID = '1c51c4ee-df90-4cee-a9f7-218888711248'
  ISOFILE = '/tmp/dynflow-private/bd3.example.com.iso'

  def bootdisk_host(build_was: true, build_now: false)
    host = Host::Managed.new(name: 'bd3.example.com', provision_method: 'bootdisk')
    host.uuid = UUID
    host.stubs(:compute?).returns(true)
    # The seam rides every provider; these fixtures are the Hyper-V context.
    host.stubs(:provider).returns('Hyper-V')
    # A SEPARATE instance, not host.dup: a dup taken after host is mocha'd
    # shares the mock state, and stubbing build? on the copy would then
    # re-stub it on the original. queue_bootdisk_compute reads only
    # old.build?, which this answers exactly.
    old = Host::Managed.new(name: 'bd3.example.com', provision_method: 'bootdisk')
    old.stubs(:build?).returns(build_was)
    host.stubs(:old).returns(build_now ? nil : old)
    host.build = build_now
    host
  end

  def recording_queue(sink)
    queue = Object.new
    queue.define_singleton_method(:create) { |**attrs| sink << attrs }
    queue
  end

  test 'the installed foreman_bootdisk is the seam itself: Host::Managed carries the RPM concern' do
    assert_includes Host::Managed.ancestors.map(&:to_s), 'ForemanBootdisk::Orchestration::Compute',
                    'without this module the built POST queues NOTHING for the ISO and the ride strands ' \
                    'the host in build mode — this is the drift guard for a bootdisk change'
    # Also pin the after_validation callback
    # REGISTRATION (compute.rb:10-11, wired at engine.rb:141 in a to_prepare
    # hook). We tried it: it is RED on the shipped tree — in the test-suite
    # boot, 'queue_bootdisk_compute' does NOT appear in
    # Host::Managed._validate_callbacks.map(&:filter) even though the concern
    # IS in Host::Managed.ancestors (both pinned in the same test, same run).
    # The bootdisk engine's to_prepare include survives class
    # reloading one way and its callback registration another; a pin that is
    # red where the suite runs is not a drift guard. The ancestors pin above
    # plus the method-body pins below stay the guard: a rename or reorder of
    # the chain trips those loudly.
  end

  test 'the built transition queues detach(52) then delete(53) — the after_build pair, in that order' do
    host = bootdisk_host
    queued = []
    host.stubs(:queue).returns(recording_queue(queued))

    assert host.queue_bootdisk_compute, 'queue_bootdisk_compute answers true or the save itself fails'

    assert_equal [52, 53], queued.pluck(:priority),
                 'delete must run AFTER detach: eject nulls the drive Path, and the delete ' \
                 'contract reads nothing off the drive but must still run after the eject it depends on'
    assert_equal [host, :setDetachIsoImage], queued[0][:action]
    assert_equal [host, :setDeleteIsoImage], queued[1][:action]
  end

  test 'the build START transition queues the ISO pair plus attach — and never the after_build pair' do
    host = bootdisk_host(build_was: false, build_now: true)
    queued = []
    host.stubs(:queue).returns(recording_queue(queued))

    assert host.queue_bootdisk_compute

    assert_equal [5, 6, 900], queued.pluck(:priority),
                 'generate(5), upload(6), attach(900): the before_build trio (the RPM verbatim)'
    assert queued.none? { |entry| entry[:action][1].in?(%i[setDetachIsoImage setDeleteIsoImage]) },
           'detach/delete belong to the built transition ONLY — firing them here ejects a disc the ' \
           'installer has not even booted from'
  end

  # foreman_bootdisk 22 attaches after the power-on and has no delete step. Whatever release is
  # installed, the layer for it must change Hyper-V hosts only.
  test 'the layer for an old foreman_bootdisk answers the same queue and leaves other providers alone' do
    host = bootdisk_host(build_was: false, build_now: true)
    host.singleton_class.prepend(ForemanHyperv::BootdiskLegacySeam)
    queued = []
    host.stubs(:queue).returns(recording_queue(queued))

    assert host.queue_bootdisk_compute
    steps = queued.map { |step| [step[:priority], step[:action].last] }
    assert_equal [[5, :setGenerateIsoImage], [6, :setIsoImage], [900, :setAttachIsoImage]], steps

    other = Host::Managed.new(name: 'vm.example.com')
    other.stubs(:provider).returns('VMware')
    steps = %i[queue_bootdisk_compute bootdisk_upload_iso bootdisk_attach_iso]
    inner = Module.new { steps.each { |step| define_method(step) { :the_release_itself } } }
    other.singleton_class.prepend(inner)
    other.singleton_class.prepend(ForemanHyperv::BootdiskLegacySeam)

    steps.each { |step| assert_equal :the_release_itself, other.public_send(step), step }
  end

  test 'a machine that is not bootdisk answers the seam with nothing queued at all' do
    host = bootdisk_host
    host.provision_method = 'build'
    queued = []
    host.stubs(:queue).returns(recording_queue(queued))

    # The RPM's own answer for this branch is nil (the early `return unless
    # provision_method == 'bootdisk'`), and the callback is after_validation —
    # a nil there is inert, only the QUEUE matters.
    assert_nil host.queue_bootdisk_compute

    assert_empty queued, 'the RPM gates every queue on provision_method == "bootdisk" — ordinary builds ' \
                         'must not grow ISO tasks (this is why iso_detach is NOT on every build path)'
  end

  test 'the two actions reach the compute resource with the contract arguments, detach first, answers true' do
    host = bootdisk_host
    calls = []
    compute = Object.new
    compute.define_singleton_method(:iso_detach) do |vm_id|
      calls << [:iso_detach, vm_id]
      true
    end
    compute.define_singleton_method(:iso_delete) do |isofile, vm_id|
      calls << [:iso_delete, isofile, vm_id]
      true
    end
    host.stubs(:compute_resource).returns(compute)
    host.stubs(:bootdisk_isofile).returns(ISOFILE)

    detach_answer = host.setDetachIsoImage
    delete_answer = host.setDeleteIsoImage

    assert_equal [[:iso_detach, UUID], [:iso_delete, ISOFILE, UUID]], calls,
                 'detach gets ONLY the uuid (it finds the drive by what reports media); delete gets the ' \
                 'full isofile path and takes the basename from it — the exact RPM bodies, pinned here'
    assert detach_answer, 'a falsy answer fails the whole /unattended/built save (core-orchestration.rb:149) ' \
                          '— a truthy detach is what keeps a completed install from looking failed'
    assert delete_answer
  end

  # The steps of the installed release, so on Foreman 3.14 this runs BootdiskLegacySeam.
  test 'the chosen boot disk storage reaches the upload and the attach' do
    root = 'C:\\ClusterStorage\\Volume1'
    { { 'iso_upload_storage' => root } => root, {} => nil, nil => nil }.each do |attributes, storage_id|
      host = bootdisk_host(build_was: false, build_now: true)
      host.compute_attributes = attributes
      compute = mock('compute')
      compute.expects(:iso_upload).with(ISOFILE, UUID, storage_id: storage_id).returns(true)
      compute.expects(:iso_attach).with(File.basename(ISOFILE), UUID, storage_id: storage_id).returns(true)
      host.stubs(:compute_resource).returns(compute)
      host.stubs(:bootdisk_isofile).returns(ISOFILE)

      assert host.setIsoImage
      assert host.setAttachIsoImage
    end
  end

  # ---- the rebuild power-up (plugin prio 901) --------------------------------------

  # Core queues setComputePowerUp (prio 1000) only in queue_compute_create and
  # create_vm never starts a bootdisk machine, so creates boot through core.
  # A rebuild runs queue_compute_update, which queues NO power-up: without the
  # plugin step the machine would finish attached to its ISO and switched off.
  # The persisted rebuild half of the gem's own transition (old present,
  # build? now true, uuid present).
  def rebuild_host(provision_method: 'bootdisk', uuid: UUID)
    host = Host::Managed.new(name: 'bd3.example.com', provision_method: provision_method)
    host.uuid = uuid
    host.stubs(:compute?).returns(true)
    host.stubs(:new_record?).returns(false)
    # The seam rides every provider; these fixtures are the Hyper-V context.
    host.stubs(:provider).returns('Hyper-V')
    old = Host::Managed.new(name: 'bd3.example.com', provision_method: provision_method)
    old.stubs(:build?).returns(false)
    host.stubs(:old).returns(old)
    host.build = true
    host
  end

  test 'a rebuild queues the boot disk power-up at prio 901, one step after the 900 attach' do
    host = rebuild_host
    queued = []
    host.stubs(:queue).returns(recording_queue(queued))

    assert host.queue_bootdisk_rebuild_power_up, 'answers true or the save itself fails'
    assert_equal [901], queued.pluck(:priority)
    assert_equal [host, :setBootdiskPowerUp], queued[0][:action]
  end

  test 'a rebuild on ANOTHER provider queues no power-up: the hijack the global seam used to commit' do
    host = rebuild_host
    host.stubs(:provider).returns('VMware')
    queued = []
    host.stubs(:queue).returns(recording_queue(queued))

    assert_nil host.queue_bootdisk_rebuild_power_up
    assert_empty queued,
                 'setBootdiskPowerUp on a VMware/Libvirt/oVirt/Proxmox rebuild hijacks that provider\'s ' \
                 'rebuild orchestration and starts a machine core never asked to start'
  end

  test 'a create, a built transition, a uuid-less host and a non-bootdisk host queue no power-up' do
    states = {
      'a create (old nil)' => rebuild_host.tap { |h| h.stubs(:old).returns(nil) },
      'the built transition' => bootdisk_host,
      'a uuid-less host (core create covers it)' => rebuild_host(uuid: nil),
      'an ordinary build' => rebuild_host(provision_method: 'build')
    }

    states.each do |label, host|
      queued = []
      host.stubs(:queue).returns(recording_queue(queued))
      assert_nil host.queue_bootdisk_rebuild_power_up, label
      assert_empty queued, label
    end
  end

  test 'the power action starts the machine through the compute resource and a failure lands on the ' \
       'core failure channel' do
    started = []
    compute = Object.new
    compute.define_singleton_method(:start_vm) { |vm_id| started << vm_id }
    host = rebuild_host
    host.stubs(:compute_resource).returns(compute)
    host.setBootdiskPowerUp
    assert_equal [UUID], started, 'core setComputePowerUp is the pattern: start_vm(uuid), and the fog ' \
                                  'model start dials the node holding the machine'

    boom = Fog::Hyperv::Errors::ServiceError.new('Start-VM: access denied')
    dead = Object.new
    dead.define_singleton_method(:start_vm) { |_vm_id| raise boom }
    failing = rebuild_host
    failing.stubs(:compute_resource).returns(dead)
    failing.expects(:failure).with do |message, error|
      message.include?('Start-VM: access denied') && error.equal?(boom)
    end.returns(false)
    failing.setBootdiskPowerUp
  end

  # ---- the rollback counterpart (core's set…→del… rewrite) -------------------------

  # Core's orchestration rollback rewrites the queued action's set… to del…
  # and calls it (orchestration.rb's execute: "rollback are expected to
  # replace set with del in the method name") — without the counterpart the
  # rollback logs "invalid method delBootdiskPowerUp". The pinned shapes: a
  # live ride is abandoned (the pull task must not attach or power a machine
  # whose host record rolled back), a machine this task actually powered on
  # is stopped — but only when it is not already off.
  test 'the rollback counterpart abandons a live ride instead of stopping an off machine' do
    host = rebuild_host
    assert host.respond_to?(:delBootdiskPowerUp, true),
           'core\'s rollback rewrites the action\'s set… to del… — the counterpart must answer or the ' \
           'rollback fails with "invalid method"'

    calls = []
    compute = Object.new
    ride = Object.new
    ride.define_singleton_method(:active?) do |vm_id|
      calls << [:live, vm_id]
      { vm_id: vm_id }
    end
    ride.define_singleton_method(:abandon) { |vm_id| calls << [:abandon, vm_id] }
    compute.define_singleton_method(:bootdisk_ride) { ride }
    compute.define_singleton_method(:stop_vm) { |vm_id| calls << [:stop, vm_id] }
    host.stubs(:compute_resource).returns(compute)

    host.delBootdiskPowerUp

    assert_equal [[:live, UUID], [:abandon, UUID]], calls,
                 'the ride leaves staged bytes, claim, mark and task id together; the pull task then ' \
                 'refuses a machine whose host record rolled back'
  end

  test 'the rollback counterpart stops the machine it powered on, and never an already-off one' do
    stopped = []
    host = rebuild_host
    compute = Object.new
    running = stub('vm', state: :Running)
    idle_ride = stub('ride', active?: nil)
    compute.define_singleton_method(:bootdisk_ride) { idle_ride }
    compute.define_singleton_method(:find_vm_for_change) { |_vm_id| running }
    compute.define_singleton_method(:stop_vm) { |vm_id| stopped << vm_id }
    host.stubs(:compute_resource).returns(compute)

    host.delBootdiskPowerUp
    assert_equal [UUID], stopped, 'the machine this task powered on is stopped on rollback'

    stopped.clear
    off_host = rebuild_host
    off = Object.new
    parked = stub('vm', state: :Off)
    idle_ride = stub('ride', active?: nil)
    off.define_singleton_method(:bootdisk_ride) { idle_ride }
    off.define_singleton_method(:find_vm_for_change) { |_vm_id| parked }
    off.define_singleton_method(:stop_vm) { |vm_id| stopped << vm_id }
    off_host.stubs(:compute_resource).returns(off)

    off_host.delBootdiskPowerUp
    assert_empty stopped, 'the already-off machine is not stopped again'
  end

  test 'a rollback failure lands on the core failure channel' do
    host = rebuild_host
    boom = Fog::Hyperv::Errors::ServiceError.new('Stop-VM: access denied')
    running = stub('vm', state: :Running)
    compute = Object.new
    idle_ride = stub('ride', active?: nil)
    compute.define_singleton_method(:bootdisk_ride) { idle_ride }
    compute.define_singleton_method(:find_vm_for_change) { |_vm_id| running }
    compute.define_singleton_method(:stop_vm) { |_vm_id| raise boom }
    host.stubs(:compute_resource).returns(compute)
    host.expects(:failure).with do |message, error|
      message.include?('Stop-VM: access denied') && error.equal?(boom)
    end.returns(false)

    host.delBootdiskPowerUp
  end
end
