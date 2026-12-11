# frozen_string_literal: true

require 'test_helper'
require 'active_support/test_case'
require 'logger'

# The Host::Managed-side compute-orchestration contract, pinned on a plain
# double: core's orchestration acts on exactly the return values these methods
# answer, so a falsy super must propagate, a raising interface sync must answer
# false — the old code filed the failure and then answered true, and
# orchestration committed the next task on an update that never finished — and
# the SCVMM async create must defer core's synchronous NIC match and premature
# power-on until the job wait reconciles the machine.
#
# The concern is PREPENDED onto the double, exactly as the engine prepends
# it onto Host::Managed: `super` inside the concern reaches the double's own
# methods, and the test sets what core would answer.
class HypervHostComputeUpdateTest < ActiveSupport::TestCase
  class FakeComputeResource
    attr_writer :scvmm

    def to_s
      'test-cr'
    end

    def scvmm_management?
      @scvmm == true
    end
  end

  # The create answer's fog object as the deferral gate sees it: the transient
  # job id is what separates an async create from a synchronous one.
  class FakeScvmmServer
    attr_reader :scvmm_job_id

    def initialize(job_id)
      @scvmm_job_id = job_id
    end
  end

  # A Foreman NIC record as the row filter resolves it: the identity is the
  # record's id, and the predicate is the one hyperv_sync_interfaces uses.
  class FakeNicRecord
    attr_reader :id

    def initialize(id, physical: true)
      @id = id
      @physical = physical
    end

    def physical?
      @physical
    end
  end

  class FakeHost
    prepend ForemanHyperv::HostManagedExtensions

    attr_accessor :provider, :compute_resource, :name, :sync_error, :vm, :provision_method
    attr_writer :interfaces, :super_answer
    attr_reader :failures, :updated, :mac_match_ran, :power_up_ran

    def initialize
      @failures = []
      @super_answer = true
      @mac_match_ran = false
      @power_up_ran = false
    end

    # Core's setComputeUpdate stand-in: the answer the double is set to.
    # rubocop:disable-next Naming/MethodName
    def setComputeUpdate
      @super_answer
    end

    # Core's create-path hooks as stand-ins: the deferral tests assert which
    # side — the override or core's super — actually answered.
    def match_macs_to_nics(*)
      @mac_match_ran = true
      @super_answer
    end

    # rubocop:disable-next Naming/MethodName
    def setComputePowerUp
      @power_up_ran = true
      @super_answer
    end

    # Core's failure recorder: it answers false, and that false is a
    # contract — orchestration rolls back on it.
    def failure(message, _exception = nil)
      @failures << message
      false
    end

    # ActiveRecord's update stand-in: records what super would receive.
    def update(attributes = {})
      @updated = attributes
      true
    end

    # The concern's sync and the row filter both read the host's interfaces;
    # an empty list answers before any further read, and a raised error is
    # the failure the sync contract pins.
    def interfaces
      raise @sync_error if @sync_error

      @interfaces ||= []
    end

    def logger
      @logger ||= Logger.new(File::NULL)
    end

    # The concern's failure message is localized; the double answers the
    # msgid unchanged, the way an untranslated catalog would.
    def _(text)
      text
    end
  end

  def build_host(provider: 'Hyper-V', super_answer: true)
    host = FakeHost.new
    host.provider = provider
    host.compute_resource = FakeComputeResource.new
    host.name = 'web01.example.com'
    host.super_answer = super_answer
    host
  end

  # ---- setComputeUpdate: the return value IS the contract ----------------------

  def test_a_falsy_super_propagates_and_the_sync_never_runs
    host = build_host(super_answer: false)
    # A sync that would raise if it ran: a recorded failure proves it ran.
    host.sync_error = ArgumentError.new('the sync must not run')

    assert_equal false, host.setComputeUpdate
    assert_empty host.failures,
                 'a failed super is a failed update; syncing interfaces on top of it ' \
                 'and answering true told orchestration to continue'
  end

  def test_a_raising_sync_answers_false_and_files_the_failure
    host = build_host
    host.sync_error = ArgumentError.new('no matching interface')

    assert_equal false, host.setComputeUpdate
    assert_equal 1, host.failures.size
    assert_includes host.failures.first, 'no matching interface'
  end

  def test_a_hyper_v_host_with_a_good_sync_answers_true
    host = build_host

    assert_equal true, host.setComputeUpdate
    assert_empty host.failures
  end

  def test_other_providers_pass_the_super_answer_through
    host = build_host(provider: 'Libvirt', super_answer: false)
    host.sync_error = ArgumentError.new('the sync must not run')

    assert_equal false, host.setComputeUpdate
    assert_empty host.failures
  end

  # ---- update / hyperv_add_attributes: either key spelling is the submission ---

  def test_update_copies_interface_rows_into_the_compute_side_under_either_key
    ['compute_attributes', :compute_attributes].each do |outer_key|
      host = build_host
      attributes = { outer_key => {},
                     'interfaces_attributes' => { '0' => { 'switch_name' => 'vSwitch0' } } }

      host.update(attributes)

      compute = attributes[outer_key]
      assert_equal({ '0' => { 'switch_name' => 'vSwitch0' } }, compute['interfaces_attributes'],
                   "#{outer_key.inspect}: the compute side must see the rows the form posted")
    end
  end

  def test_update_without_interface_rows_leaves_the_payload_alone
    host = build_host
    attributes = { 'compute_attributes' => { 'memory_startup' => 1 } }

    host.update(attributes)

    assert_equal({ 'memory_startup' => 1 }, attributes['compute_attributes'])
  end

  def test_other_providers_skip_the_copy_entirely
    host = build_host(provider: 'Libvirt')
    attributes = { 'compute_attributes' => { 'memory_startup' => 1 },
                   'interfaces_attributes' => { '0' => { 'switch_name' => 'vSwitch0' } } }

    host.update(attributes)

    assert_equal({ 'memory_startup' => 1 }, attributes['compute_attributes'],
                 "the copy is the plugin's; other providers' payloads stay theirs")
  end

  # ---- the copy is the adapter's copy: only physical interfaces ride -------

  # BMC, bond, bridge and virtual (VLAN-alias) rows carry no Hyper-V adapter.
  # Copying them used to hand them to the save path, which grew one adapter
  # per row on every edit — five edits, five extra adapters on a running Gen 2
  # machine. A row with a Foreman id is resolved to its record and asked the
  # same physical? question the sync asks; a new row must name itself a
  # managed interface and not declare itself virtual.
  def test_only_physical_rows_reach_the_compute_side
    host = build_host
    host.interfaces = [FakeNicRecord.new('nic-1'), FakeNicRecord.new('bmc-1', physical: false)]
    attributes = { 'compute_attributes' => {},
                   'interfaces_attributes' => {
                     '0' => { 'id' => 'nic-1', 'identifier' => 'net0' },
                     '1' => { 'id' => 'bmc-1', 'type' => 'Nic::BMC' },
                     '2' => { 'type' => 'Nic::Bond' },
                     '3' => { 'type' => 'Nic::Managed', 'virtual' => 'true', 'attached_to' => 'net0' },
                     '4' => { 'type' => 'Nic::Managed' },
                     '5' => { 'identifier' => 'net1' },
                     '6' => { 'id' => 'ghost-9' }
                   } }

    host.update(attributes)

    copied = attributes['compute_attributes']['interfaces_attributes']
    assert_equal %w[0 4 5], copied.keys,
                 'the physical row, the new managed row, and the row that names no type; ' \
                 'BMC, bond, virtual alias, and the unresolvable id stay out'
  end

  def test_an_array_submission_is_copied_with_its_indexes
    host = build_host
    attributes = { 'compute_attributes' => {},
                   'interfaces_attributes' => [{ 'type' => 'Nic::Managed' }, { 'type' => 'Nic::BMC' }] }

    host.update(attributes)

    assert_equal({ 0 => { 'type' => 'Nic::Managed' } }, attributes['compute_attributes']['interfaces_attributes'],
                 'the API posts an array; the compute side still sees indexed rows')
  end

  # ---- the SCVMM async-create deferral: match + power-on ride the job wait ----

  # The SCVMM create is asynchronous: core reuses the create answer's fog
  # object (carrying the transient job id) from setCompute through
  # setComputeDetails and setComputePowerUp, so the deferral gate sees it at
  # both. While the job runs the machine has no hardware — core's synchronous
  # NIC match and premature power-on must defer; every other shape takes super.
  def build_deferral_host(scvmm:, job_id:, provider: 'Hyper-V')
    host = build_host(provider: provider)
    host.compute_resource.scvmm = scvmm
    host.vm = FakeScvmmServer.new(job_id)
    host
  end

  def test_an_async_scvmm_create_defers_the_nic_match
    host = build_deferral_host(scvmm: true, job_id: 'job-1')

    assert_equal true, host.match_macs_to_nics(:mac)
    refute host.mac_match_ran, "the deferral must keep core's synchronous match from running"
  end

  def test_an_async_scvmm_create_defers_the_power_on
    host = build_deferral_host(scvmm: true, job_id: 'job-1')

    assert_equal true, host.setComputePowerUp
    refute host.power_up_ran, 'the job wait owns the post-create start; core must not race it'
  end

  # The bootdisk create passes start_after: false to the job wait — core's
  # power-on (or BootdiskPull's deferred step after the ISO attaches) owns
  # it. Deferring power-on here as well left the machine off: neither path
  # powered it on.
  def test_a_bootdisk_scvmm_create_defers_the_nic_match_but_not_the_power_on
    host = build_deferral_host(scvmm: true, job_id: 'job-1')
    host.provision_method = 'bootdisk'

    assert_equal true, host.match_macs_to_nics(:mac)
    refute host.mac_match_ran, 'the machine has no hardware until the job completes'
    assert_equal true, host.setComputePowerUp
    assert host.power_up_ran, 'the bootdisk create relies on this path to power the machine on'
  end

  def test_a_synchronous_create_matches_and_powers_up_through_core
    host = build_deferral_host(scvmm: true, job_id: nil)

    assert_equal true, host.match_macs_to_nics(:mac)
    assert host.mac_match_ran
    assert_equal true, host.setComputePowerUp
    assert host.power_up_ran
  end

  def test_direct_mode_defers_nothing
    host = build_deferral_host(scvmm: false, job_id: 'job-1')

    assert_equal true, host.match_macs_to_nics(:mac)
    assert host.mac_match_ran
    assert_equal true, host.setComputePowerUp
    assert host.power_up_ran
  end

  def test_a_non_hyper_v_host_defers_nothing
    host = build_deferral_host(scvmm: true, job_id: 'job-1', provider: 'Libvirt')

    assert_equal true, host.match_macs_to_nics(:mac)
    assert host.mac_match_ran
  end

  def test_a_reloaded_machine_with_no_live_job_id_matches_through_core
    host = build_deferral_host(scvmm: true, job_id: 'job-1')
    host.vm = nil

    assert_equal true, host.match_macs_to_nics(:mac)
    assert host.mac_match_ran
  end
end
