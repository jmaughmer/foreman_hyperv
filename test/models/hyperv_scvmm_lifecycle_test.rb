# frozen_string_literal: true

require 'test_helper'
require 'active_support/test_case'
require_relative '../support/scvmm_lifecycle_double'
require_relative '../support/fake_cache_store'

# The SCVMM lifecycle, driven through the prepended entry's branches: the
# compound create's two-way answer map (ScvmmJobWait handoff,
# StrandIndeterminate), the placement and fabric-membership gates that run
# BEFORE any wire, the named-change save, the fail-closed checkpoint destroy,
# and the finisher's reconcile/grants/deferred-power (the poll itself rides
# ScvmmJobWait, pinned in its own suite). Every refusal names what
# was refused and nothing was asked of the SCVMM server; nothing is torn down
# blindly — an unknown outcome raises StrandIndeterminate and a failed create
# never removes the machine.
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

class HypervScvmmLifecycleTest < ActiveSupport::TestCase
  alias assert_not refute

  CR_URL = 'http://vmm.example:5985/wsman'
  VM_GUID = '6cc7ff7b-2d34-4b52-8f97-5f0fef77e04e'
  SCVMM_ID = '0f9e8d7c-6b5a-4938-2c1b-0a9f8e7d6c5b'
  CLOUD_ID = 'a1b2c3d4-e5f6-4a7b-8c9d-0e1f2a3b4c5d'
  GROUP_ID = '8b9c0d1e-2f3a-4b4c-5d6e-7f8091a2b3c4'
  HOST_ID = '7a8b9c0d-1e2f-4a3b-4c5d-6e7f8091a2b3'
  TEMPLATE_ID = '9c0d1e2f-3a4b-4c5d-6e7f-8091a2b3c4d5'
  PROFILE_ID = '0d1e2f3a-4b5c-4d6e-7f80-91a2b3c4d5e6'
  STORAGE_ID = '1e2f3a4b-5c6d-4e7f-8091-a2b3c4d5e6f7'
  GUEST_OS_PROFILE_ID = '2a3b4c5d-6e7f-4890-91a2-b3c4d5e6f708'
  NETWORK_ID = '1a2b3c4d-5e6f-4a7b-8c9d-0e1f2a3b4c5d'
  JOB_ID = '2f3a4b5c-6d7e-4f80-91a2-b3c4d5e6f708'

  def setup
    unless FOREMAN_BOOT || (defined?(Rails) && Rails.application)
      skip 'Needs a booted Foreman (rake test:plugins): these cover the SCVMM lifecycle.'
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

  def build_scvmm_cr(answers = {})
    cr = ForemanHyperv::Hyperv.new(name: 'scvmm-cr', url: CR_URL, user: 'u', password: 'p')
    cr.hyperv_management_mode = 'scvmm'
    cr.stubs(:client).returns(TestSupport::ScvmmLifecycleFogDouble.new(answers))
    # The create's avoid list reads every MAC Foreman knows: the default
    # answers an empty table.
    nic_relation = stub('nic-relation')
    nic_relation.stubs(:not).returns(nic_relation)
    nic_relation.stubs(:pluck).returns([])
    Nic::Base.stubs(:where).returns(nic_relation)
    # The fabric answers an empty world unless a test names one: the gates
    # read the typed readers, never the wire, for membership.
    %i[scvmm_clouds scvmm_hosts scvmm_host_groups scvmm_clusters scvmm_csvs
       scvmm_vm_templates scvmm_hardware_profiles scvmm_storage_classifications
       scvmm_guest_os_profiles].each do |reader|
      cr.stubs(reader).returns([])
    end
    cr.stubs(:drop_cluster_route)
    cr.bootdisk_ride.stubs(:abandon)
    cr
  end

  def cloud_row
    { id: CLOUD_ID, name: 'cloud-1', host_group_ids: [GROUP_ID] }
  end

  def create_attrs(overrides = {})
    {
      name: 'vm-1',
      cloud_id: CLOUD_ID,
      placement_path: 'C:\\ClusterStorage\\Volume1\\vm-1',
      generation: 2,
      memory_startup: 2 * 1024 * 1024 * 1024,
      processor_count: 2,
      start: false
    }.merge(overrides)
  end

  def completed_answer
    { vm: { id: VM_GUID, scvmm_id: SCVMM_ID, name: 'vm-1', state: :Running },
      job: { id: JOB_ID, name: 'create', status: 'Completed' }, completed: true,
      existing_adapter_ids: [] }
  end

  # ---- the compound create: no synchronous path ---------------------------------

  # The wire never answers a completed machine (fog's create answers
  # immediately — its contract pins completed as always false), so even a job
  # that already finished hands off to the wait: its first tick finds the
  # terminal state and finishes it. The HTTP request itself never waits.
  def test_a_job_that_already_finished_still_hands_off_the_wait_finishes_it
    cr = build_scvmm_cr(new_scvmm_vm: completed_answer)
    cr.stubs(:scvmm_clouds).returns([cloud_row])
    t0 = Time.now.utc
    Time.stubs(:now).returns(t0)
    cr.stubs(:effective_scvmm_job_timeout).returns(1800)
    wait_input = { compute_resource_id: cr.id, job_id: JOB_ID, scvmm_id: SCVMM_ID, vm_name: 'vm-1',
                   deadline_at: t0.to_i + 1800, host_expected: false, start_after: true, interfaces: [],
                   post_create_payload: { cloud: CLOUD_ID, existing_adapter_ids: [] } }
    ForemanTasks.expects(:async_task).with(ForemanHyperv::ScvmmJobWait, **wait_input)

    server = cr.create_vm(create_attrs(start: true))

    assert_equal VM_GUID, server.id
    assert_equal JOB_ID, server.scvmm_job_id
    assert_equal 0, server.starts, 'the power rides the wait\'s finisher, not the create'
    assert_equal 1, cr.client.call_count(:new_scvmm_vm)
  end

  # A boot disk transfer must find both before it can look at the new machine.
  def test_the_pending_marker_and_the_alias_are_written_before_the_job_wait_starts
    cr = build_scvmm_cr(new_scvmm_vm: completed_answer)
    cr.stubs(:scvmm_clouds).returns([cloud_row])
    Rails.stubs(:cache).returns(ActiveSupport::Cache::MemoryStore.new)
    seen = nil
    ForemanTasks.expects(:async_task).with do |_klass, input|
      seen = [cr.scvmm_job_completion.read_ready(SCVMM_ID), cr.bootdisk_ride.canonical_id(VM_GUID), input[:deadline_at]]
    end

    cr.create_vm(create_attrs)

    marker, canonical, deadline_at = seen
    assert_equal({ 'state' => 'pending', 'job_id' => JOB_ID, 'deadline_at' => deadline_at },
                 marker.except('write_token', 'generation'))
    assert marker['write_token'].present?
    assert marker['generation'].present?
    assert_equal SCVMM_ID, canonical
  end

  def test_a_failed_pending_write_refuses_to_schedule_the_job_wait
    cr = build_scvmm_cr(new_scvmm_vm: completed_answer)
    cr.stubs(:scvmm_clouds).returns([cloud_row])
    cr.scvmm_job_completion.stubs(:write_pending).returns(false)
    ForemanTasks.expects(:async_task).never

    error = assert_raises(Foreman::Exception) { cr.create_vm(create_attrs) }

    assert_includes error.message, 'pending marker'
  end

  def test_the_create_job_identity_is_available_to_the_bootdisk_ticket
    cr = build_scvmm_cr(new_scvmm_vm: completed_answer)
    cr.stubs(:scvmm_clouds).returns([cloud_row])
    ForemanTasks.stubs(:async_task).returns(stub(id: 'wait-1'))

    cr.create_vm(create_attrs(provision_method: 'bootdisk'))
    staged = stub(url: 'https://foreman.test/iso', nonce: 'nonce', sha256: 'sha', bytes: 1)
    payload = cr.bootdisk_scvmm_ticket_payload('host.iso', VM_GUID, staged, nil)

    assert_equal JOB_ID, payload[:job_id]
  end

  def test_the_compound_create_maps_the_intent_and_rides_one_shell
    cr = build_scvmm_cr(new_scvmm_vm: completed_answer)
    cr.stubs(:scvmm_clouds).returns([cloud_row])

    cr.create_vm(create_attrs(notes: 'lab machine'))

    intent = cr.client.last_kwargs(:new_scvmm_vm)
    assert_equal 'vm-1', intent[:name]
    assert_equal CLOUD_ID, intent[:cloud]
    assert_equal 'C:\\ClusterStorage\\Volume1\\vm-1', intent[:path]
    assert_equal 2048, intent[:memory]
    assert_equal 2, intent[:cpu_count]
    assert_equal 'lab machine', intent[:description]
    assert_equal 2, intent[:generation]
    # No NIC or disk rows: the create composes NO children.
    assert_equal [], intent[:network_adapters]
    assert_equal [], intent[:hard_drives]
    assert_equal 1, cr.client.call_count(:new_scvmm_vm)
  end

  def test_a_bootdisk_machine_is_never_powered_during_its_own_build
    cr = build_scvmm_cr(new_scvmm_vm: completed_answer)
    cr.stubs(:scvmm_clouds).returns([cloud_row])

    server = cr.create_vm(create_attrs(start: true, provision_method: 'bootdisk'))

    assert_equal 0, server.starts
  end

  def test_the_secure_boot_template_rides_gen2_only
    cr = build_scvmm_cr(new_scvmm_vm: completed_answer)
    cr.stubs(:scvmm_clouds).returns([cloud_row])

    cr.create_vm(create_attrs(secure_boot_enabled: true))
    assert_equal 'MicrosoftUEFICertificateAuthority', cr.client.last_kwargs(:new_scvmm_vm)[:secure_boot_template]
    assert_equal true, cr.client.last_kwargs(:new_scvmm_vm)[:secure_boot_enabled],
                 'the strict boolean rides every named ask — a plain false is no longer dropped'

    # A Generation 1 machine refuses the ask instead of dropping it.
    cr2 = build_scvmm_cr(new_scvmm_vm: completed_answer)
    cr2.stubs(:scvmm_clouds).returns([cloud_row])
    error = assert_raises(ForemanHyperv::OperationRefused) do
      cr2.create_vm(create_attrs(secure_boot_enabled: true, generation: 1))
    end
    assert_includes error.message, 'Generation 1'
    assert_equal 0, cr2.client.call_count(:new_scvmm_vm)
  end

  # ---- the compound create: handoff and indeterminate --------------------------

  def test_a_job_rides_the_handoff_and_the_machine_answers_untracked
    cr = build_scvmm_cr(new_scvmm_vm: { vm: { id: VM_GUID, scvmm_id: SCVMM_ID, name: 'vm-1' },
                                        job: { id: JOB_ID, name: 'clone', status: 'Running' },
                                        completed: false })
    cr.stubs(:scvmm_clouds).returns([cloud_row])
    t0 = Time.now.utc
    Time.stubs(:now).returns(t0)
    cr.stubs(:effective_scvmm_job_timeout).returns(1800)
    wait_input = { compute_resource_id: cr.id, job_id: JOB_ID, scvmm_id: SCVMM_ID, vm_name: 'vm-1',
                   deadline_at: t0.to_i + 1800, host_expected: false, start_after: false, interfaces: [],
                   post_create_payload: { cloud: CLOUD_ID, existing_adapter_ids: [] } }
    ForemanTasks.expects(:async_task).with(ForemanHyperv::ScvmmJobWait, **wait_input)

    server = cr.create_vm(create_attrs)

    assert_equal JOB_ID, server.scvmm_job_id
    assert_nil server.scvmm_status, "the job's state is not the machine's state — the row carries it"
    assert_equal 0, server.starts
  end

  def test_a_deferred_power_rides_the_handoff
    cr = build_scvmm_cr(new_scvmm_vm: { vm: { id: VM_GUID, scvmm_id: SCVMM_ID, name: 'vm-1' },
                                        job: { id: JOB_ID, name: 'clone', status: 'Running' },
                                        completed: false })
    cr.stubs(:scvmm_clouds).returns([cloud_row])
    t0 = Time.now.utc
    Time.stubs(:now).returns(t0)
    cr.stubs(:effective_scvmm_job_timeout).returns(1800)
    # A host create names a provision method — the wait reconciles against the
    # host's committed row; the deferred power rides the handoff.
    wait_input = { compute_resource_id: cr.id, job_id: JOB_ID, scvmm_id: SCVMM_ID, vm_name: 'vm-1',
                   deadline_at: t0.to_i + 1800, host_expected: true, start_after: true, interfaces: [],
                   post_create_payload: { cloud: CLOUD_ID, existing_adapter_ids: [] } }
    ForemanTasks.expects(:async_task).with(ForemanHyperv::ScvmmJobWait, **wait_input)

    cr.create_vm(create_attrs(start: true, provision_method: 'pxe'))
  end

  def test_no_materialized_machine_is_indeterminate_not_a_teardown
    cr = build_scvmm_cr(new_scvmm_vm: { vm: nil, job: { id: JOB_ID, name: 'clone', status: 'Running' },
                                        completed: false })
    cr.stubs(:scvmm_clouds).returns([cloud_row])
    ForemanTasks.expects(:async_task).never

    error = assert_raises(ForemanHyperv::StrandIndeterminate) { cr.create_vm(create_attrs) }

    assert_includes error.message, JOB_ID
  end

  def test_no_machine_and_no_job_is_indeterminate_too
    cr = build_scvmm_cr(new_scvmm_vm: { vm: nil, job: nil, completed: false })
    cr.stubs(:scvmm_clouds).returns([cloud_row])

    assert_raises(ForemanHyperv::StrandIndeterminate) { cr.create_vm(create_attrs) }
  end

  def test_a_materialized_row_without_a_job_returns_the_machine_untracked
    cr = build_scvmm_cr(new_scvmm_vm: { vm: { id: VM_GUID, scvmm_id: SCVMM_ID, name: 'vm-1' },
                                        job: nil, completed: false })
    cr.stubs(:scvmm_clouds).returns([cloud_row])
    ForemanTasks.expects(:async_task).never

    server = cr.create_vm(create_attrs)

    assert_equal VM_GUID, server.id
  end

  def test_a_transport_failure_mid_create_is_indeterminate
    cr = build_scvmm_cr(new_scvmm_vm: Fog::Hyperv::Errors::ServiceError.new('the wire dropped'))
    cr.stubs(:scvmm_clouds).returns([cloud_row])

    error = assert_raises(ForemanHyperv::StrandIndeterminate) { cr.create_vm(create_attrs) }

    assert_includes error.message, 'the wire dropped', 'the capture keeps the real error message'
  end

  # The capture interpolates the raw error into the refusal, and Foreman's
  # Exception#message runs that message through `% @params` — a stray % or a
  # control character in the raw error crashes the read. Sanitize first.
  def test_the_transport_capture_sanitizes_the_raw_error_message
    malicious = StandardError.new("wire dropped\x00 with %s and %{evil} tokens")
    cr = build_scvmm_cr(new_scvmm_vm: malicious)
    cr.stubs(:scvmm_clouds).returns([cloud_row])

    error = assert_raises(ForemanHyperv::StrandIndeterminate) { cr.create_vm(create_attrs) }

    assert_includes error.message, 'wire dropped', 'the sanitized capture keeps the readable core'
    refute_includes error.message, "\x00"
    refute_includes error.message, '%s'
    refute_includes error.message, '%{evil}'
  end

  def test_a_refusal_or_a_kwarg_guard_re_raises_without_indeterminate
    cr = build_scvmm_cr(new_scvmm_vm: Fog::Hyperv::Errors::OperationRefused.new('refused'))
    cr.stubs(:scvmm_clouds).returns([cloud_row])
    assert_raises(Fog::Hyperv::Errors::OperationRefused) { cr.create_vm(create_attrs) }

    cr2 = build_scvmm_cr(new_scvmm_vm: ArgumentError.new('a blank vm_host requires a cloud or host_group'))
    cr2.stubs(:scvmm_clouds).returns([cloud_row])
    assert_raises(ArgumentError) { cr2.create_vm(create_attrs) }
  end

  # ---- the placement and membership gates: refused before any wire --------------

  def test_cloud_and_host_group_together_refuse_before_any_wire
    cr = build_scvmm_cr
    cr.stubs(:scvmm_clouds).returns([cloud_row])

    error = assert_raises(ForemanHyperv::OperationRefused) do
      cr.create_vm(create_attrs(host_group_id: GROUP_ID))
    end

    assert_includes error.message, 'ONE placement scope'
    assert_equal 0, cr.client.call_count(:new_scvmm_vm)
  end

  def test_no_scope_and_no_host_refuses_before_any_wire
    cr = build_scvmm_cr

    assert_raises(ForemanHyperv::OperationRefused) do
      cr.create_vm(create_attrs(cloud_id: nil))
    end
    assert_equal 0, cr.client.call_count(:new_scvmm_vm)
  end

  def test_a_scope_the_fabric_does_not_name_refuses
    cr = build_scvmm_cr

    assert_raises(ForemanHyperv::OperationRefused) { cr.create_vm(create_attrs) }
    assert_equal 0, cr.client.call_count(:new_scvmm_vm)
  end

  def test_a_host_outside_the_named_scope_refuses
    cr = build_scvmm_cr
    cr.stubs(:scvmm_clouds).returns([cloud_row])
    cr.stubs(:scvmm_hosts).returns([{ id: HOST_ID, name: 'node2', host_group_id: 'another-group' }])

    assert_raises(ForemanHyperv::OperationRefused) do
      cr.create_vm(create_attrs(vm_host: 'node2'))
    end
    assert_equal 0, cr.client.call_count(:new_scvmm_vm)
  end

  def test_a_host_inside_the_named_scope_passes
    cr = build_scvmm_cr(new_scvmm_vm: completed_answer)
    cr.stubs(:scvmm_clouds).returns([cloud_row])
    cr.stubs(:scvmm_hosts).returns([{ id: HOST_ID, name: 'node1', host_group_id: GROUP_ID }])

    cr.create_vm(create_attrs(vm_host: 'node1'))

    assert_equal 1, cr.client.call_count(:new_scvmm_vm)
  end

  def test_a_template_or_profile_or_storage_the_fabric_does_not_name_refuses
    cr = build_scvmm_cr
    cr.stubs(:scvmm_clouds).returns([cloud_row])

    assert_raises(ForemanHyperv::OperationRefused) { cr.create_vm(create_attrs(vm_template_id: TEMPLATE_ID)) }
    assert_raises(ForemanHyperv::OperationRefused) { cr.create_vm(create_attrs(hardware_profile_id: PROFILE_ID)) }
    assert_raises(ForemanHyperv::OperationRefused) do
      cr.create_vm(create_attrs(storage_classification_id: STORAGE_ID))
    end
    assert_equal 0, cr.client.call_count(:new_scvmm_vm)
  end

  def test_a_named_template_that_the_fabric_names_passes
    cr = build_scvmm_cr(new_scvmm_vm: completed_answer)
    cr.stubs(:scvmm_clouds).returns([cloud_row])
    cr.stubs(:scvmm_vm_templates).returns([{ id: TEMPLATE_ID, name: 'template-1' }])

    cr.create_vm(create_attrs(vm_template_id: TEMPLATE_ID))

    intent = cr.client.last_kwargs(:new_scvmm_vm)
    assert_equal TEMPLATE_ID, intent[:vm_template]
    # A clone's generation comes from its template — the intent carries none.
    assert_nil intent[:generation]
  end

  def test_the_create_forwards_the_guest_os_profile_and_guest_computer_name
    cr = build_scvmm_cr(new_scvmm_vm: completed_answer)
    cr.stubs(:scvmm_clouds).returns([cloud_row])
    cr.stubs(:scvmm_guest_os_profiles).returns([{ id: GUEST_OS_PROFILE_ID, name: 'Windows Server' }])

    cr.create_vm(create_attrs(guest_os_profile_id: GUEST_OS_PROFILE_ID,
                              guest_computer_name: '  guest-1  '))

    intent = cr.client.last_kwargs(:new_scvmm_vm)
    assert_equal GUEST_OS_PROFILE_ID, intent[:guest_os_profile]
    assert_equal 'guest-1', intent[:computer_name]
  end

  # ---- the refused keys ----------------------------------------------------------

  def test_tpm_true_rides_the_create_intent
    cr = build_scvmm_cr(new_scvmm_vm: completed_answer)
    cr.stubs(:scvmm_clouds).returns([cloud_row])

    cr.create_vm(create_attrs(tpm_enabled: true, generation: 2))

    assert cr.client.last_kwargs(:new_scvmm_vm)[:tpm_enabled]
  end

  def test_a_gen1_template_clone_with_tpm_refuses_before_the_wire
    cr = build_scvmm_cr
    cr.stubs(:scvmm_clouds).returns([cloud_row])
    cr.stubs(:scvmm_vm_templates).returns([{ id: TEMPLATE_ID, name: 'template-1', generation: 1 }])

    error = assert_raises(ForemanHyperv::OperationRefused) do
      cr.create_vm(create_attrs(vm_template_id: TEMPLATE_ID, tpm_enabled: true))
    end

    assert_includes error.message, 'Generation 2'
    assert_equal 0, cr.client.call_count(:new_scvmm_vm)
  end

  def test_a_gen2_template_bootdisk_clone_with_tpm_rides_the_create
    cr = build_scvmm_cr(new_scvmm_vm: completed_answer)
    cr.stubs(:scvmm_clouds).returns([cloud_row])
    cr.stubs(:scvmm_vm_templates).returns([{ id: TEMPLATE_ID, name: 'template-1', generation: 2 }])

    cr.create_vm(create_attrs(vm_template_id: TEMPLATE_ID, provision_method: 'bootdisk', tpm_enabled: true))

    assert cr.client.last_kwargs(:new_scvmm_vm)[:tpm_enabled]
    assert_equal 1, cr.client.call_count(:new_scvmm_vm)
  end

  def test_a_blank_vm_create_without_a_gen2_generation_refuses_tpm
    [1, nil].each do |generation|
      cr = build_scvmm_cr
      cr.stubs(:scvmm_clouds).returns([cloud_row])

      error = assert_raises(ForemanHyperv::OperationRefused, "generation #{generation.inspect}") do
        cr.create_vm(create_attrs(generation: generation, tpm_enabled: true))
      end

      assert_includes error.message, 'Generation 2'
      assert_equal 0, cr.client.call_count(:new_scvmm_vm)
    end
  end

  def test_a_disabled_tpm_on_a_template_clone_rides_false
    cr = build_scvmm_cr(new_scvmm_vm: completed_answer)
    cr.stubs(:scvmm_clouds).returns([cloud_row])
    cr.stubs(:scvmm_vm_templates).returns([{ id: TEMPLATE_ID, name: 'template-1', generation: 2 }])

    cr.create_vm(create_attrs(vm_template_id: TEMPLATE_ID, tpm_enabled: false))

    assert_equal false, cr.client.last_kwargs(:new_scvmm_vm)[:tpm_enabled]
  end

  def test_tpm_create_refuses_ineligible_scvmm_host_before_the_wire
    cases = [
      [{ hyper_v_version: '6.3.9600', virtualization_platform: 'HyperV', attestation_status: 'Passed' }, 'below 10.0'],
      [{ hyper_v_version: '10.0.26100', virtualization_platform: 'HyperV', attestation_status: 'Failed' }, 'Failed'],
      [{ hyper_v_version: '10.0.26100', virtualization_platform: 'VMwareESX' }, 'not Hyper-V']
    ]
    cases.each do |host_attrs, expected|
      cr = build_scvmm_cr
      cr.stubs(:scvmm_hosts).returns([{ id: 'h-1', name: 'old-hv.example.com' }.merge(host_attrs)])
      cr.stubs(:scvmm_clouds).returns([cloud_row])

      error = assert_raises(ForemanHyperv::OperationRefused, expected) do
        cr.create_vm(create_attrs(vm_host: 'old-hv.example.com', generation: 2, tpm_enabled: true))
      end

      assert_includes error.message, expected
      assert_equal 0, cr.client.call_count(:new_scvmm_vm)
    end
  end

  def test_a_non_numeric_hyper_v_version_fails_open_for_tpm
    cr = build_scvmm_cr(new_scvmm_vm: completed_answer)
    cr.stubs(:scvmm_clouds).returns([cloud_row])
    cr.stubs(:scvmm_hosts).returns(
      [{ id: HOST_ID, name: 'node1', host_group_id: GROUP_ID, hyper_v_version: 'unknown' }]
    )

    cr.create_vm(create_attrs(vm_host: 'node1', generation: 2, tpm_enabled: true))

    assert_equal 1, cr.client.call_count(:new_scvmm_vm)
  end

  def test_enabling_tpm_on_edit_refuses_when_the_current_host_does_not_support_tpm
    cr = build_scvmm_cr
    cr.stubs(:scvmm_hosts).returns(
      [{ id: HOST_ID, name: 'node1', host_group_id: GROUP_ID, attestation_status: 'Failed' }]
    )
    vm = stub('vm', generation: 2, tpm_enabled: false, computer_name: 'node1')
    changes = {}

    error = assert_raises(ForemanHyperv::OperationRefused) do
      cr.send(:scvmm_tpm_change, changes, vm, { tpm_enabled: '1' })
    end

    assert_includes error.message, 'node1'
    assert_empty changes
  end

  def test_tpm_create_refuses_scope_when_no_host_supports_tpm
    cr = build_scvmm_cr
    cr.stubs(:scvmm_clouds).returns([cloud_row.merge(host_group_ids: [GROUP_ID])])
    cr.stubs(:scvmm_hosts).returns(
      [{ id: 'h-1', name: 'old-hv.example.com', host_group_id: GROUP_ID,
         hyper_v_version: '6.3.9600', virtualization_platform: 'HyperV' }]
    )

    error = assert_raises(ForemanHyperv::OperationRefused) do
      cr.create_vm(create_attrs(cloud_id: CLOUD_ID, generation: 2, tpm_enabled: true))
    end

    assert_includes error.message, 'supports virtual TPM'
    assert_equal 0, cr.client.call_count(:new_scvmm_vm)
  end

  # The create gate reads NIC intent nested; a hand-built FLAT row key would
  # drop silently. The refusal names the key AND the nesting it belongs under —
  # SCVMM carries these keys, just not at the top level.
  def test_a_flat_nic_key_is_refused_naming_the_nesting_it_belongs_under
    cr = build_scvmm_cr
    cr.stubs(:scvmm_clouds).returns([cloud_row])

    error = assert_raises(ForemanHyperv::OperationRefused) do
      cr.create_vm(create_attrs(vm_network_id: NETWORK_ID))
    end

    assert_includes error.message, 'vm_network_id'
    assert_includes error.message, 'interfaces_attributes'
    assert_equal 0, cr.client.call_count(:new_scvmm_vm)
  end

  def test_a_disk_row_missing_the_wires_demands_refuses
    cr = build_scvmm_cr
    cr.stubs(:scvmm_clouds).returns([cloud_row])

    error = assert_raises(ForemanHyperv::OperationRefused) do
      cr.create_vm(create_attrs(volumes_attributes: { '0' => { bus: 0, lun: 0 } }))
    end

    assert_includes error.message, 'name'
    assert_not_includes error.message, 'path', 'the disk path is optional — it inherits the machine placement'
    assert_equal 0, cr.client.call_count(:new_scvmm_vm)
  end

  def test_a_new_disk_refuses_a_name_with_path_syntax
    ['../evil', 'a\\b', 'a/b', "bad\nname"].each do |name|
      cr = build_scvmm_cr
      cr.stubs(:scvmm_clouds).returns([cloud_row])

      error = assert_raises(ForemanHyperv::OperationRefused, name.inspect) do
        cr.create_vm(create_attrs(volumes_attributes: {
                                    '0' => { bus: '0', lun: '1', name: name, size: GIB }
                                  }))
      end

      assert_includes error.message, 'plain file name'
      assert_equal 0, cr.client.call_count(:new_scvmm_vm)
    end
  end

  def test_a_new_disk_refuses_a_path_with_traversal_or_a_forward_slash
    ['C:\\ClusterStorage\\..\\evil', 'C:/ClusterStorage/Volume1/disk', "C:\\bad\npath"].each do |path|
      cr = build_scvmm_cr
      cr.stubs(:scvmm_clouds).returns([cloud_row])

      error = assert_raises(ForemanHyperv::OperationRefused, path.inspect) do
        cr.create_vm(create_attrs(volumes_attributes: {
                                    '0' => { bus: '0', lun: '1', name: 'data1', size: GIB, path: path }
                                  }))
      end

      assert_includes error.message, 'disk path'
      assert_equal 0, cr.client.call_count(:new_scvmm_vm)
    end
  end

  def test_a_disk_row_without_a_path_rides_the_machines_own_placement
    cr = build_scvmm_cr(new_scvmm_vm: completed_answer)
    cr.stubs(:scvmm_clouds).returns([cloud_row])

    cr.create_vm(create_attrs(volumes_attributes: { '0' => { bus: '0', lun: '1', name: 'data1',
                                                             size: 32 * GIB } }))

    drives = cr.client.last_kwargs(:new_scvmm_vm)[:hard_drives]
    assert_equal 1, drives.size
    assert_not drives.first.key?(:path), 'a blank path rides no -Path: SCVMM places the disk itself'
    assert_equal 'data1', drives.first[:file_name]
  end

  # ---- the disk surface: the create's children, the save walk, the expand ----

  GIB = 1024 * 1024 * 1024
  DRIVE_ID = '3a4b5c6d-7e8f-4091-a2b3-c4d5e6f70819'

  def test_the_creates_disk_children_ride_the_wires_full_composition
    cr = build_scvmm_cr(new_scvmm_vm: completed_answer)
    cr.stubs(:scvmm_clouds).returns([cloud_row])
    volumes = { '0' => { bus: '0', lun: '1', path: 'C:\\ClusterStorage\\Volume1\\vm-1\\data1',
                         name: 'data1', size: 32 * GIB } }

    cr.create_vm(create_attrs(volumes_attributes: volumes))

    drives = cr.client.last_kwargs(:new_scvmm_vm)[:hard_drives]
    assert_equal 1, drives.size
    assert_equal 'C:\\ClusterStorage\\Volume1\\vm-1\\data1', drives.first[:path]
    assert_equal '0', drives.first[:bus]
    assert_equal '1', drives.first[:lun]
    assert_equal 'data1', drives.first[:file_name]
    assert_equal 32 * GIB, drives.first[:size]
    assert_equal 1, cr.client.call_count(:new_scvmm_vm)
  end

  def test_an_mb_form_disk_create_keeps_the_requested_size
    cr = build_scvmm_cr(new_scvmm_vm: completed_answer)
    cr.stubs(:scvmm_clouds).returns([cloud_row])
    volumes = { '0' => { bus: '0', lun: '1', name: 'data1', size_mb: '16000' } }

    cr.create_vm(create_attrs(volumes_attributes: volumes))

    drives = cr.client.last_kwargs(:new_scvmm_vm)[:hard_drives]
    assert_equal 1, drives.size
    assert_equal 16_000 * 1_048_576, drives.first[:size]
  end

  def test_a_unit_form_disk_create_converts_gb_and_tb_to_bytes
    cr = build_scvmm_cr(new_scvmm_vm: completed_answer)
    cr.stubs(:scvmm_clouds).returns([cloud_row])
    volumes = {
      '0' => { bus: '0', lun: '0', name: 'osdisk', size_value: '32', size_unit: 'GB' },
      '1' => { bus: '0', lun: '2', name: 'datadisk', size_value: '1', size_unit: 'TB' }
    }

    cr.create_vm(create_attrs(volumes_attributes: volumes))

    drives = cr.client.last_kwargs(:new_scvmm_vm)[:hard_drives]
    assert_equal [32 * GIB, 1024 * GIB], drives.pluck(:size)
  end

  def test_a_create_reads_a_disk_size_that_an_api_client_names_size_bytes
    cr = build_scvmm_cr(new_scvmm_vm: completed_answer)
    cr.stubs(:scvmm_clouds).returns([cloud_row])

    cr.create_vm(create_attrs(volumes_attributes: { '0' => { bus: '0', lun: '1', name: 'data1',
                                                             size_bytes: 32 * GIB } }))

    assert_equal [32 * GIB], cr.client.last_kwargs(:new_scvmm_vm)[:hard_drives].pluck(:size)
  end

  # Fog refuses these rows as well, but on an edit only after the settings are written.
  BAD_NEW_DISKS = [
    [{ size: nil }, 'MiB'], [{ size: '' }, 'MiB'], [{ size: 0 }, 'MiB'], [{ size: -1_048_576 }, 'MiB'],
    [{ size: 1_048_577 }, 'MiB'], [{ size: '10.5' }, 'MiB'], [{ size_mb: 'abc' }, 'MiB'],
    [{ controller_type: 'NVMe' }, 'SCSI or IDE'], [{ bus: '4' }, 'bus from 0 to 3'], [{ bus: 'a' }, 'bus from 0 to 3'],
    [{ lun: '64' }, 'LUN from 0 to 63'], [{ controller_type: 'ide', lun: '2' }, 'LUN from 0 to 1']
  ].freeze

  def test_a_new_disk_that_fog_would_refuse_stops_the_edit_before_any_write
    BAD_NEW_DISKS.each do |change, message|
      cr = build_scvmm_cr(get_scvmm_vm: { VM_GUID => { id: VM_GUID, scvmm_id: SCVMM_ID, name: 'vm-1' } })
      disk = { bus: '0', lun: '1', name: 'data1', size: GIB }.merge(change)

      error = assert_raises(ForemanHyperv::OperationRefused, change.inspect) do
        cr.save_vm(VM_GUID, processor_count: 4, volumes_attributes: { '0' => disk })
      end

      assert_includes error.message, message
      assert_equal 0, cr.client.call_count(:set_scvmm_vm), change.inspect
      assert_equal 0, cr.client.call_count(:edit_scvmm_vm_devices), change.inspect
    end
  end

  def test_a_new_disk_that_fog_would_refuse_stops_the_create
    BAD_NEW_DISKS.each do |change, message|
      cr = build_scvmm_cr
      cr.stubs(:scvmm_clouds).returns([cloud_row])
      disk = { bus: '0', lun: '1', name: 'data1', size: GIB }.merge(change)

      error = assert_raises(ForemanHyperv::OperationRefused, change.inspect) do
        cr.create_vm(create_attrs(volumes_attributes: { '0' => disk }))
      end

      assert_includes error.message, message
      assert_equal 0, cr.client.call_count(:new_scvmm_vm)
    end
  end

  def test_the_last_slot_of_each_controller_is_accepted
    [{ bus: 3, lun: 63 }, { bus: '3', lun: '63', controller_type: 'scsi' },
     { bus: '0', lun: '1', controller_type: 'IDE' }].each do |slot|
      cr = build_scvmm_cr(get_scvmm_vm: { VM_GUID => { id: VM_GUID, scvmm_id: SCVMM_ID, name: 'vm-1' } })

      cr.save_vm(VM_GUID, volumes_attributes: { '0' => { name: 'data1', size: GIB }.merge(slot) })

      assert_equal slot[:lun], drive_row(cr, 'add')[:lun]
    end
  end

  def test_a_blank_generation_is_refused_unless_a_template_decides_it
    cr = build_scvmm_cr
    cr.stubs(:scvmm_clouds).returns([cloud_row])
    error = assert_raises(Foreman::Exception) { cr.create_vm(create_attrs(generation: '')) }
    assert_includes error.message, 'generation'
    assert_equal 0, cr.client.call_count(:new_scvmm_vm)

    cr2 = build_scvmm_cr(new_scvmm_vm: completed_answer)
    cr2.stubs(:scvmm_clouds).returns([cloud_row])
    cr2.stubs(:scvmm_vm_templates).returns([{ id: TEMPLATE_ID, name: 'template-1', generation: 2 }])
    cr2.create_vm(create_attrs(generation: '', vm_template_id: TEMPLATE_ID))
    assert_equal 1, cr2.client.call_count(:new_scvmm_vm)
  end

  def test_the_create_names_the_machine_by_short_name_by_default
    cr = build_scvmm_cr(new_scvmm_vm: completed_answer)
    cr.stubs(:scvmm_clouds).returns([cloud_row])

    cr.create_vm(create_attrs(name: 'vm-1.example.com'))

    assert_equal 'vm-1', cr.client.last_kwargs(:new_scvmm_vm)[:name],
                 'the default style drops the domain from the create name'
  end

  def test_the_create_names_the_machine_by_fqdn_when_the_style_says_so
    cr = build_scvmm_cr(new_scvmm_vm: completed_answer)
    cr.hyperv_vm_name_style = 'fqdn'
    cr.stubs(:scvmm_clouds).returns([cloud_row])

    cr.create_vm(create_attrs(name: 'vm-1.example.com'))

    assert_equal 'vm-1.example.com', cr.client.last_kwargs(:new_scvmm_vm)[:name]
  end

  def test_the_creates_disk_children_carry_the_named_disk_type
    cr = build_scvmm_cr(new_scvmm_vm: completed_answer)
    cr.stubs(:scvmm_clouds).returns([cloud_row])
    volumes = { '0' => { bus: '0', lun: '1', name: 'data1', size: 32 * GIB, disk_type: 'Fixed' } }

    cr.create_vm(create_attrs(volumes_attributes: volumes))

    drives = cr.client.last_kwargs(:new_scvmm_vm)[:hard_drives]
    assert_equal 'Fixed', drives.first[:disk_type]
  end

  def test_a_disk_row_with_an_unknown_disk_type_refuses_before_any_wire
    cr = build_scvmm_cr
    cr.stubs(:scvmm_clouds).returns([cloud_row])

    error = assert_raises(Foreman::Exception) do
      cr.create_vm(create_attrs(volumes_attributes: { '0' => { bus: '0', lun: '1', name: 'data1',
                                                               size: 32 * GIB, disk_type: 'Differencing' } }))
    end

    assert_includes error.message, 'Differencing'
    assert_equal 0, cr.client.call_count(:new_scvmm_vm)
  end

  def test_the_storage_classification_rides_the_disks_and_refuses_without_them
    cr = build_scvmm_cr
    cr.stubs(:scvmm_clouds).returns([cloud_row])
    cr.stubs(:scvmm_storage_classifications).returns([{ id: STORAGE_ID, name: 'sc-1' }])

    # A classification with no disk to govern refuses before any wire.
    error = assert_raises(ForemanHyperv::OperationRefused) do
      cr.create_vm(create_attrs(storage_classification_id: STORAGE_ID))
    end
    assert_includes error.message, 'storage classification'
    assert_equal 0, cr.client.call_count(:new_scvmm_vm)

    cr2 = build_scvmm_cr(new_scvmm_vm: completed_answer)
    cr2.stubs(:scvmm_clouds).returns([cloud_row])
    cr2.stubs(:scvmm_storage_classifications).returns([{ id: STORAGE_ID, name: 'sc-1' }])
    cr2.create_vm(create_attrs(storage_classification_id: STORAGE_ID,
                               volumes_attributes: { '0' => { bus: '0', lun: '0',
                                                              path: 'C:\\ClusterStorage\\Volume1\\vm-1\\d',
                                                              name: 'd', size: 1 * GIB } }))
    drives = cr2.client.last_kwargs(:new_scvmm_vm)[:hard_drives]
    assert_equal STORAGE_ID, drives.first[:storage_classification]

    # A template clone already carries its own OS disk, so a leftover
    # classification with no extra volume rows is accepted.
    cr3 = build_scvmm_cr(new_scvmm_vm: completed_answer)
    cr3.stubs(:scvmm_clouds).returns([cloud_row])
    cr3.stubs(:scvmm_vm_templates).returns([{ id: TEMPLATE_ID, name: 'tmpl-1' }])
    cr3.stubs(:scvmm_storage_classifications).returns([{ id: STORAGE_ID, name: 'sc-1' }])
    cr3.create_vm(create_attrs(vm_template_id: TEMPLATE_ID, storage_classification_id: STORAGE_ID))
    assert_equal 1, cr3.client.call_count(:new_scvmm_vm)
  end

  def test_the_save_time_disk_add_carries_the_wires_full_composition
    cr = build_scvmm_cr(
      get_scvmm_vm: { VM_GUID => { id: VM_GUID, scvmm_id: SCVMM_ID, name: 'vm-1' } }
    )

    cr.save_vm(VM_GUID, volumes_attributes: { '0' => { bus: '0', lun: '1', name: 'data1',
                                                       path: 'C:\\ClusterStorage\\Volume1\\vm-1\\data1',
                                                       size: 32 * GIB, disk_type: 'Fixed' } })

    assert_equal VM_GUID, cr.client.last_kwargs(:edit_scvmm_vm_devices)[:id]
    kwargs = drive_row(cr, 'add')
    assert_equal 'data1', kwargs[:file_name]
    assert_equal '0', kwargs[:bus]
    assert_equal '1', kwargs[:lun]
    assert_equal 'C:\\ClusterStorage\\Volume1\\vm-1\\data1', kwargs[:path]
    assert_equal 32 * GIB, kwargs[:size]
    assert_equal 'Fixed', kwargs[:disk_type]
    assert_not kwargs.key?(:name), 'the add verb carries no name parameter — the file name rides it'
  end

  def test_the_save_time_disk_add_carries_the_named_disk_type
    cr = build_scvmm_cr(
      get_scvmm_vm: { VM_GUID => { id: VM_GUID, scvmm_id: SCVMM_ID, name: 'vm-1' } }
    )

    cr.save_vm(VM_GUID, volumes_attributes: { '0' => { bus: '0', lun: '1', name: 'data1',
                                                       path: 'C:\\ClusterStorage\\Volume1\\vm-1\\data1',
                                                       size: 32 * GIB, disk_type: 'Fixed' } })

    assert_equal 'Fixed', drive_row(cr, 'add')[:disk_type]
  end

  def test_an_expanded_disk_rides_the_expand_verb
    cr = saved_drive_cr(32 * GIB)

    cr.save_vm(VM_GUID, volumes_attributes: { '0' => { id: DRIVE_ID, size: 64 * GIB } })

    assert_equal [VM_GUID, SCVMM_ID], cr.client.last_kwargs(:edit_scvmm_vm_devices).values_at(:id, :scvmm_id)
    kwargs = drive_row(cr, 'expand')
    assert_equal DRIVE_ID, kwargs[:hard_disk_drive_id]
    assert_equal 64 * GIB, kwargs[:size]
  end

  def test_a_disk_grows_when_an_api_client_names_the_size_size_bytes
    cr = saved_drive_cr(32 * GIB)

    cr.save_vm(VM_GUID, volumes_attributes: { '0' => { id: DRIVE_ID, size_bytes: 64 * GIB } })

    assert_equal 64 * GIB, drive_row(cr, 'expand')[:size]
  end

  def test_a_shrinking_disk_refuses_before_any_wire
    cr = saved_drive_cr(32 * GIB)

    error = assert_raises(ForemanHyperv::OperationRefused) do
      cr.save_vm(VM_GUID, volumes_attributes: { '0' => { id: DRIVE_ID, size: 16 * GIB } })
    end

    assert_includes error.message, 'Shrinking'
    assert_equal 0, cr.client.call_count(:edit_scvmm_vm_devices)
  end

  def test_a_fractional_disk_expansion_refuses_before_any_wire
    cr = saved_drive_cr(32 * GIB)

    error = assert_raises(ForemanHyperv::OperationRefused) do
      cr.save_vm(VM_GUID, volumes_attributes: { '0' => { id: DRIVE_ID, size: (64 * GIB) + (512 * 1024 * 1024) } })
    end

    assert_includes error.message, 'whole GiB'
    assert_equal 0, cr.client.call_count(:edit_scvmm_vm_devices)
  end

  def test_an_unchanged_disk_size_makes_no_wire_call
    cr = saved_drive_cr(32 * GIB)

    cr.save_vm(VM_GUID, volumes_attributes: { '0' => { id: DRIVE_ID, size: 32 * GIB } })

    assert_equal 0, cr.client.call_count(:edit_scvmm_vm_devices)
    assert_equal 0, cr.client.call_count(:set_scvmm_vm)
  end

  def test_a_disk_the_machine_does_not_carry_refuses_the_resize
    cr = build_scvmm_cr(
      get_scvmm_vm: { VM_GUID => { id: VM_GUID, scvmm_id: SCVMM_ID, name: 'vm-1' } },
      get_scvmm_vm_display_summary: { hard_drives: [] }
    )

    error = assert_raises(ForemanHyperv::OperationRefused) do
      cr.save_vm(VM_GUID, volumes_attributes: { '0' => { id: DRIVE_ID, size: 64 * GIB } })
    end

    assert_includes error.message, 'not on the machine'
    assert_equal 0, cr.client.call_count(:edit_scvmm_vm_devices)
  end

  # The machine carrying the one drive the resize comparison reads.
  def saved_drive_cr(current_bytes)
    build_scvmm_cr(
      get_scvmm_vm: { VM_GUID => { id: VM_GUID, scvmm_id: SCVMM_ID, name: 'vm-1' } },
      get_scvmm_vm_display_summary: { hard_drives: [{ id: DRIVE_ID, size: current_bytes }] }
    )
  end

  # The one disk row of the one device call.
  def drive_row(cr, action)
    assert_equal 1, cr.client.call_count(:edit_scvmm_vm_devices), 'an edit makes one device call'
    rows = cr.client.last_kwargs(:edit_scvmm_vm_devices)[:hard_drives]
    assert_equal [action], rows.pluck(:action)
    rows.first
  end

  # ---- the save ------------------------------------------------------------------

  def test_a_named_edit_rides_only_the_named_change
    cr = build_scvmm_cr(
      get_scvmm_vm: { VM_GUID => { id: VM_GUID, scvmm_id: SCVMM_ID, name: 'vm-1' } },
      set_scvmm_vm: { id: VM_GUID, name: 'vm-1', processor_count: 4 }
    )

    cr.save_vm(VM_GUID, processor_count: 4)

    kwargs = cr.client.last_kwargs(:set_scvmm_vm)
    assert_equal VM_GUID, kwargs[:id]
    assert_equal 4, kwargs[:cpu_count]
    assert_not kwargs.key?(:memory)
    assert_not kwargs.key?(:name)
    assert_equal 1, cr.client.call_count(:set_scvmm_vm)
  end

  def test_the_save_rides_tpm_true
    cr = build_scvmm_cr(
      get_scvmm_vm: { VM_GUID => { id: VM_GUID, scvmm_id: SCVMM_ID, name: 'vm-1', generation: :UEFI,
                                   state: :Off, tpm_enabled: false } },
      set_scvmm_vm: { id: VM_GUID, name: 'vm-1', tpm_enabled: true }
    )

    cr.save_vm(VM_GUID, tpm_enabled: true)

    assert cr.client.last_kwargs(:set_scvmm_vm)[:tpm_enabled]
    assert_equal 1, cr.client.call_count(:set_scvmm_vm)
  end

  def test_the_save_merges_the_rows_reply_without_a_reload
    cr = build_scvmm_cr(
      get_scvmm_vm: { VM_GUID => { id: VM_GUID, scvmm_id: SCVMM_ID, name: 'vm-1' } },
      set_scvmm_vm: { id: VM_GUID, name: 'vm-1', processor_count: 4 }
    )

    server = cr.save_vm(VM_GUID, name: 'vm-1', processor_count: 4)

    assert_equal 0, server.reloads,
                 'the edit\'s own answer rides back — the trailing reload never pays a second shell'
    assert_equal 4, server.processor_count
  end

  def test_the_save_removes_a_marked_disk
    ['1', true, 'true'].each do |flag|
      cr = saved_drive_cr(32 * GIB)

      cr.save_vm(VM_GUID, volumes_attributes: { '0' => { id: DRIVE_ID, _delete: flag } })

      assert_equal DRIVE_ID, drive_row(cr, 'remove')[:hard_disk_drive_id], flag.inspect
    end
  end

  def test_the_removal_of_a_disk_that_is_gone_changes_nothing
    cr = saved_drive_cr(32 * GIB)

    cr.save_vm(VM_GUID, volumes_attributes: { '0' => { id: VM_GUID, _delete: '1' } })

    assert_equal 0, cr.client.call_count(:edit_scvmm_vm_devices)
  end

  # ---- the edit's named changes: the diff, the notes, the secure boot, the gates ----

  def test_an_edit_that_changes_nothing_composes_no_write
    cr = build_scvmm_cr(
      get_scvmm_vm: { VM_GUID => { id: VM_GUID, scvmm_id: SCVMM_ID, name: 'vm-1', notes: 'lab machine',
                                   memory_startup: 2 * 1024 * 1024 * 1024, processor_count: 2 } }
    )

    cr.save_vm(VM_GUID, name: 'vm-1', notes: 'lab machine',
                        memory_startup: 2 * 1024 * 1024 * 1024, processor_count: 2)

    assert_equal 0, cr.client.call_count(:set_scvmm_vm), 'a named change equal to the row is absence, not a write'
  end

  def test_the_edit_maps_notes_to_the_wires_description_and_clears_it
    cr = build_scvmm_cr(
      get_scvmm_vm: { VM_GUID => { id: VM_GUID, scvmm_id: SCVMM_ID, name: 'vm-1', notes: 'old' } },
      set_scvmm_vm: { id: VM_GUID }
    )

    cr.save_vm(VM_GUID, notes: 'new')
    assert_equal 'new', cr.client.last_kwargs(:set_scvmm_vm)[:description]
    assert_not cr.client.last_kwargs(:set_scvmm_vm).key?(:notes), 'fog carries no notes parameter'

    cr.save_vm(VM_GUID, notes: '')
    assert_equal '', cr.client.last_kwargs(:set_scvmm_vm)[:description], 'a blank clears the description'
  end

  def test_the_rollback_replays_false_and_the_true_form_rides
    cr = build_scvmm_cr(
      get_scvmm_vm: { VM_GUID => { id: VM_GUID, scvmm_id: SCVMM_ID, name: 'vm-1', generation: :UEFI,
                                   state: :Off, tpm_enabled: false } },
      set_scvmm_vm: { id: VM_GUID, name: 'vm-1', tpm_enabled: true }
    )

    # Core's rollback replay carries the setting's false form: it rides through
    # (a nil row reads as false, so a replayed false is no change either).
    cr.save_vm(VM_GUID, tpm_enabled: false)
    cr.save_vm(VM_GUID, dynamic_memory_enabled: false)
    assert_equal 0, cr.client.call_count(:set_scvmm_vm)

    cr.save_vm(VM_GUID, tpm_enabled: true)
    assert cr.client.last_kwargs(:set_scvmm_vm)[:tpm_enabled]
  end

  def test_the_edit_refuses_tpm_on_gen1
    cr = build_scvmm_cr(
      get_scvmm_vm: { VM_GUID => { id: VM_GUID, scvmm_id: SCVMM_ID, name: 'vm-1', generation: :BIOS } }
    )

    error = assert_raises(ForemanHyperv::OperationRefused) { cr.save_vm(VM_GUID, tpm_enabled: true) }

    assert_includes error.message, 'Generation 2'
    assert_equal 0, cr.client.call_count(:set_scvmm_vm)
  end

  def test_the_edit_gates_secure_boot_on_the_machines_generation
    cr = build_scvmm_cr(
      get_scvmm_vm: { VM_GUID => { id: VM_GUID, scvmm_id: SCVMM_ID, name: 'vm-1', generation: :UEFI } },
      set_scvmm_vm: { id: VM_GUID }
    )

    cr.save_vm(VM_GUID, secure_boot_enabled: true)
    kwargs = cr.client.last_kwargs(:set_scvmm_vm)
    assert_equal true, kwargs[:secure_boot_enabled]
    assert_equal 'MicrosoftUEFICertificateAuthority', kwargs[:secure_boot_template]

    cr2 = build_scvmm_cr(
      get_scvmm_vm: { VM_GUID => { id: VM_GUID, scvmm_id: SCVMM_ID, name: 'vm-1', generation: :BIOS } }
    )
    error = assert_raises(ForemanHyperv::OperationRefused) { cr2.save_vm(VM_GUID, secure_boot_enabled: true) }
    assert_includes error.message, 'Generation 1'
    assert_equal 0, cr2.client.call_count(:set_scvmm_vm)
  end

  # The form cannot show the current Secure Boot setting, so it offers plain UEFI.
  def test_a_form_save_that_keeps_uefi_leaves_secure_boot_alone
    cr = build_scvmm_cr(
      get_scvmm_vm: { VM_GUID => { id: VM_GUID, scvmm_id: SCVMM_ID, name: 'vm-1', notes: 'old', generation: :UEFI } },
      set_scvmm_vm: { id: VM_GUID }
    )

    cr.save_vm(VM_GUID, 'foreman_firmware' => 'uefi', 'notes' => 'new')

    kwargs = cr.client.last_kwargs(:set_scvmm_vm)
    assert_equal 'new', kwargs[:description]
    assert_not kwargs.key?(:secure_boot_enabled), 'an untouched firmware choice must not turn Secure Boot off'

    cr.save_vm(VM_GUID, 'foreman_firmware' => 'uefi_secure_boot')
    assert_equal true, cr.client.last_kwargs(:set_scvmm_vm)[:secure_boot_enabled]

    cr.save_vm(VM_GUID, secure_boot_enabled: false)
    assert_equal false, cr.client.last_kwargs(:set_scvmm_vm)[:secure_boot_enabled], 'an explicit API request still can'
  end

  def test_an_edit_of_the_startup_memory_alone_stays_inside_the_dynamic_limits
    row = { id: VM_GUID, scvmm_id: SCVMM_ID, name: 'vm-1', state: :Off, memory_startup: 2 * GIB,
            dynamic_memory_enabled: true, memory_minimum: GIB, memory_maximum: 4 * GIB }
    cr = build_scvmm_cr(get_scvmm_vm: { VM_GUID => row }, set_scvmm_vm: { id: VM_GUID })

    [GIB / 2, 8 * GIB].each do |startup|
      error = assert_raises(ForemanHyperv::OperationRefused) { cr.save_vm(VM_GUID, memory_startup: startup) }
      assert_includes error.message, 'startup memory'
    end
    assert_equal 0, cr.client.call_count(:set_scvmm_vm)

    cr.save_vm(VM_GUID, memory_startup: 3 * GIB)
    assert_equal 3072, cr.client.last_kwargs(:set_scvmm_vm)[:memory]

    static = build_scvmm_cr(get_scvmm_vm: { VM_GUID => row.merge(dynamic_memory_enabled: false) },
                            set_scvmm_vm: { id: VM_GUID })
    static.save_vm(VM_GUID, memory_startup: 8 * GIB)
    assert_equal 8192, static.client.last_kwargs(:set_scvmm_vm)[:memory], 'static memory has no limits'
  end

  def test_the_edit_refuses_zero_memory_and_cpu
    cr = build_scvmm_cr(
      get_scvmm_vm: { VM_GUID => { id: VM_GUID, scvmm_id: SCVMM_ID, name: 'vm-1' } }
    )

    error = assert_raises(Foreman::Exception) { cr.save_vm(VM_GUID, memory_startup: 0) }
    assert_includes error.message, 'memory'

    error = assert_raises(Foreman::Exception) { cr.save_vm(VM_GUID, processor_count: 0) }
    assert_includes error.message, 'CPUs'
    assert_equal 0, cr.client.call_count(:set_scvmm_vm)
  end

  def test_a_create_needs_a_placement_with_or_without_a_template
    [nil, TEMPLATE_ID].each do |template|
      cr = build_scvmm_cr
      cr.stubs(:scvmm_vm_templates).returns([{ id: TEMPLATE_ID, name: 'template-1' }])

      error = assert_raises(ForemanHyperv::OperationRefused) do
        cr.create_vm(create_attrs(cloud_id: nil, host_group_id: nil, vm_host: nil, vm_template_id: template))
      end
      assert_includes error.message, 'a cloud, a host group, or a host'
      assert_equal 0, cr.client.call_count(:new_scvmm_vm)
    end
  end

  def test_the_host_scope_refusal_sanitizes_the_echoed_host
    cr = build_scvmm_cr
    cr.stubs(:scvmm_clouds).returns([{ id: CLOUD_ID, name: 'cloud-1', host_group_ids: [GROUP_ID] }])
    cr.stubs(:scvmm_hosts).returns([{ id: HOST_ID, name: 'node%1', host_group_id: 'other-group' }])

    error = assert_raises(ForemanHyperv::OperationRefused) do
      cr.create_vm(create_attrs(vm_host: 'node%1'))
    end

    assert_includes error.message, 'node1', 'the echoed host rides Text.sanitize — the % never joins it'
    assert_equal 0, cr.client.call_count(:new_scvmm_vm)
  end

  # ---- the destroy ----------------------------------------------------------------

  def test_a_checkpointed_machine_refuses_through_the_removals_own_guard
    cr = build_scvmm_cr(
      remove_scvmm_vm: Fog::Hyperv::Errors::OperationRefused.new(
        'the virtual machine carries checkpoints; force the removal or take the checkpoints first'
      )
    )

    error = assert_raises(ForemanHyperv::OperationRefused) { cr.destroy_vm(VM_GUID) }

    assert_includes error.message, 'checkpoints'
    assert_equal 1, cr.client.call_count(:remove_scvmm_vm),
                 'the guard IS the removal — it refuses before any mutation, no pre-read pays a shell'
  end

  def test_a_clean_machine_is_removed_with_the_route_and_ride_cleaned
    cr = build_scvmm_cr(remove_scvmm_vm: { removed: true })
    cr.expects(:drop_cluster_route).with(VM_GUID)
    cr.bootdisk_ride.expects(:abandon).with(VM_GUID)

    assert cr.destroy_vm(VM_GUID)

    kwargs = cr.client.last_kwargs(:remove_scvmm_vm)
    assert_equal VM_GUID, kwargs[:id]
    assert_equal false, kwargs[:force]
    assert_equal true, kwargs[:delete_vhd]
    assert_equal 0, cr.client.call_count(:get_scvmm_vm), 'the pre-read is gone — the wire guard answers what it knows'
  end

  def test_a_missing_machine_answers_the_direct_miss_contract
    cr = build_scvmm_cr(remove_scvmm_vm: Fog::Errors::NotFound.new('no virtual machine matches'))
    cr.expects(:drop_cluster_route).with(VM_GUID)
    cr.bootdisk_ride.expects(:abandon).with(VM_GUID)

    assert cr.destroy_vm(VM_GUID)
  end

  def test_the_destroy_forgets_the_machine_s_hint
    cr = build_scvmm_cr(
      remove_scvmm_vm: { removed: true },
      get_scvmm_vm: { VM_GUID => { id: VM_GUID, scvmm_id: SCVMM_ID, name: 'vm-1' } }
    )
    previous_cache = Rails.cache
    Rails.cache = TestSupport::FakeCacheStore.new
    begin
      cr.find_vm_by_uuid(VM_GUID)
      cache = Rails.cache
      assert cache.store.keys.any? { |key| key.include?(VM_GUID.downcase) },
             'the read that named both identities filled the hint cache'

      cr.destroy_vm(VM_GUID)

      assert cache.store.keys.none? { |key| key.include?(VM_GUID.downcase) },
             "the destroyed machine's hint never rides a later lookup"
    ensure
      Rails.cache = previous_cache
    end
  end

  def test_the_save_refuses_tpm_changes_on_a_running_machine
    cr = build_scvmm_cr(
      get_scvmm_vm: { VM_GUID => { id: VM_GUID, scvmm_id: SCVMM_ID, name: 'vm-1', state: :Running,
                                   generation: :UEFI, tpm_enabled: false } },
      set_scvmm_vm: { id: VM_GUID }
    )

    error = assert_raises(ForemanHyperv::OperationRefused) { cr.save_vm(VM_GUID, tpm_enabled: true) }

    assert_includes error.message, 'tpm_enabled'
    assert_equal 0, cr.client.call_count(:set_scvmm_vm)

    cr2 = build_scvmm_cr(
      get_scvmm_vm: { VM_GUID => { id: VM_GUID, scvmm_id: SCVMM_ID, name: 'vm-1', state: :Running,
                                   generation: :UEFI, tpm_enabled: true } },
      set_scvmm_vm: { id: VM_GUID }
    )
    error = assert_raises(ForemanHyperv::OperationRefused) { cr2.save_vm(VM_GUID, tpm_enabled: false) }

    assert_includes error.message, 'tpm_enabled'
    assert_equal 0, cr2.client.call_count(:set_scvmm_vm)
  end

  def test_the_save_disables_tpm_on_an_off_machine
    cr = build_scvmm_cr(
      get_scvmm_vm: { VM_GUID => { id: VM_GUID, scvmm_id: SCVMM_ID, name: 'vm-1', state: :Off,
                                   generation: :UEFI, tpm_enabled: true } },
      set_scvmm_vm: { id: VM_GUID }
    )

    cr.save_vm(VM_GUID, tpm_enabled: false)

    assert_equal false, cr.client.last_kwargs(:set_scvmm_vm)[:tpm_enabled]
    assert_equal 1, cr.client.call_count(:set_scvmm_vm)
  end

  # ---- the finisher: reconcile, grants, deferred power ------------------------------
  #
  # The poll rides ScvmmJobWait (pinned in its own suite); the finisher is what
  # completion MEANS: the identity corrects to the materialized VMId, the
  # deferred grants and NIC map land, and the deferred power-on runs when
  # asked. It answers the machine's id — the frozen scvmm_id is the last
  # resort when no row materialized.

  def test_the_finisher_reconciles_and_powers_on
    cr = build_scvmm_cr(
      start_scvmm_vm: { started: true },
      get_scvmm_vm: { SCVMM_ID => { id: VM_GUID, scvmm_id: SCVMM_ID, name: 'vm-1' } }
    )
    cr.stubs(:sleep)
    relation = mock('relation')
    relation.stubs(:first).returns(nil)
    Host::Managed.stubs(:where).returns(relation)

    vm_id = finish(cr, start_after: true)

    assert_equal VM_GUID, vm_id
    assert_equal 1, cr.client.call_count(:start_scvmm_vm)
    assert_equal VM_GUID, cr.client.last_kwargs(:start_scvmm_vm)[:id]
    assert_equal SCVMM_ID, cr.client.last_kwargs(:start_scvmm_vm)[:scvmm_id],
                 'the deferred power-on carries the frozen identity as its hint'
  end

  def test_the_finisher_answers_the_frozen_id_when_no_row_materialized
    cr = build_scvmm_cr(get_scvmm_vm: { SCVMM_ID => { scvmm_id: SCVMM_ID, name: 'vm-1' } })
    cr.stubs(:sleep)

    vm_id = finish(cr, start_after: false)

    assert_equal SCVMM_ID, vm_id, 'the frozen identity is the last resort'
  end

  def test_the_reconcile_corrects_a_host_uuid_that_disagrees
    cr = build_scvmm_cr(
      get_scvmm_vm: { SCVMM_ID => { id: VM_GUID, scvmm_id: SCVMM_ID, name: 'vm-1' } }
    )
    host = mock('host')
    host.stubs(:uuid).returns(SCVMM_ID)
    host.expects(:update_column).with(:uuid, VM_GUID)
    Host::Managed.stubs(:where).returns(mock('relation', first: host))

    finish(cr, start_after: false)
  end

  # The job-wait vs commit race: a fast job can finish before the host-create
  # transaction commits. The bounded retry finds the host once it lands; a host
  # that never commits completes the wait — but the skip is a visible warning.
  # The expectation pins the retry itself: the pre-fix single lookup queries
  # once, finds nothing, and completes silently.
  def test_a_host_committing_after_the_job_wait_is_found_on_retry
    cr = build_scvmm_cr(
      get_scvmm_vm: { SCVMM_ID => { id: VM_GUID, scvmm_id: SCVMM_ID, name: 'vm-1' } }
    )
    host = mock('host')
    host.stubs(:uuid).returns(VM_GUID)
    relation = mock('relation')
    relation.expects(:first).twice.returns(nil, host)
    Host::Managed.stubs(:where).returns(relation)
    cr.stubs(:sleep)

    assert_equal VM_GUID, finish(cr, start_after: false)
  end

  def test_a_host_that_never_commits_warns_instead_of_skipping_silently
    cr = build_scvmm_cr(
      get_scvmm_vm: { SCVMM_ID => { id: VM_GUID, scvmm_id: SCVMM_ID, name: 'vm-1' } }
    )
    relation = mock('relation')
    relation.stubs(:first).returns(nil)
    Host::Managed.stubs(:where).returns(relation)
    cr.stubs(:sleep)
    logger = mock('logger')
    logger.expects(:warn).with { |message| message.to_s.include?('no committed host matched') }
    cr.stubs(:logger).returns(logger)

    assert_equal VM_GUID, finish(cr, start_after: false)
  end

  # The host create's safety net: a host the wait EXPECTED that never commits
  # refuses the finish before any grant or power-on — never a silent skip,
  # never a powered orphan.
  def test_a_host_create_whose_row_never_commits_refuses_the_finish
    cr = build_scvmm_cr(
      get_scvmm_vm: { SCVMM_ID => { id: VM_GUID, scvmm_id: SCVMM_ID, name: 'vm-1' } }
    )
    relation = mock('relation')
    relation.stubs(:first).returns(nil)
    Host::Managed.stubs(:where).returns(relation)
    cr.stubs(:sleep)

    error = assert_raises(Foreman::Exception) { finish(cr, start_after: true, host_expected: true) }

    assert_includes error.message, 'vm-1'
    assert_includes error.message, SCVMM_ID
    assert_equal 0, cr.client.call_count(:start_scvmm_vm), 'no power-on for an orphan'
  end

  # ---- the machine settings: dynamic memory, HA, preferred owners --------------

  CLUSTER_ID = 'c1b2c3d4-e5f6-4a7b-8c9d-0e1f2a3b4c5d'

  def clustered_host_row(name: 'node-a', cluster_id: CLUSTER_ID)
    { id: HOST_ID, name: name, host_group_id: GROUP_ID, host_cluster_id: cluster_id }
  end

  def standalone_host_row
    { id: HOST_ID, name: 'node-a', host_group_id: GROUP_ID, host_cluster_id: nil }
  end

  def test_the_create_carries_the_dynamic_memory_trio
    cr = build_scvmm_cr(new_scvmm_vm: completed_answer)
    cr.stubs(:scvmm_clouds).returns([cloud_row])

    cr.create_vm(create_attrs(dynamic_memory_enabled: 'true',
                              memory_minimum: 1 * 1024 * 1024 * 1024,
                              memory_maximum: 4 * 1024 * 1024 * 1024))

    intent = cr.client.last_kwargs(:new_scvmm_vm)
    assert_equal true, intent[:dynamic_memory_enabled]
    assert_equal 1024, intent[:memory_minimum], 'the wire\'s own unit is whole MB'
    assert_equal 4096, intent[:memory_maximum]
  end

  def test_the_create_refuses_dynamic_memory_out_of_bounds
    cr = build_scvmm_cr
    cr.stubs(:scvmm_clouds).returns([cloud_row])

    error = assert_raises(ForemanHyperv::OperationRefused) do
      cr.create_vm(create_attrs(dynamic_memory_enabled: 'true', memory_startup: 512 * 1024 * 1024,
                                memory_minimum: 1 * 1024 * 1024 * 1024,
                                memory_maximum: 4 * 1024 * 1024 * 1024))
    end

    assert_includes error.message, 'Dynamic memory'
    assert_equal 0, cr.client.call_count(:new_scvmm_vm)
  end

  def test_the_create_refuses_highly_available_on_a_standalone_host
    cr = build_scvmm_cr
    cr.stubs(:scvmm_clouds).returns([cloud_row])
    cr.stubs(:scvmm_hosts).returns([standalone_host_row])

    error = assert_raises(ForemanHyperv::OperationRefused) do
      cr.create_vm(create_attrs(vm_host: 'node-a', highly_available: 'true'))
    end

    assert_includes error.message, 'failover cluster'
    assert_equal 0, cr.client.call_count(:new_scvmm_vm)
  end

  def test_the_create_refuses_highly_available_when_the_scope_names_no_clustered_host
    cr = build_scvmm_cr
    cr.stubs(:scvmm_clouds).returns([cloud_row])
    cr.stubs(:scvmm_hosts).returns([standalone_host_row])

    error = assert_raises(ForemanHyperv::OperationRefused) do
      cr.create_vm(create_attrs(highly_available: 'true'))
    end

    assert_includes error.message, 'failover cluster'
    assert_equal 0, cr.client.call_count(:new_scvmm_vm)
  end

  def test_the_create_refuses_highly_available_off_a_cluster_shared_volume
    cr = build_scvmm_cr
    cr.stubs(:scvmm_clouds).returns([cloud_row])
    cr.stubs(:scvmm_hosts).returns([clustered_host_row])
    cr.stubs(:scvmm_csvs).returns([{ cluster_name: 'cluster-1', name: 'CSV1' }])

    error = assert_raises(ForemanHyperv::OperationRefused) do
      cr.create_vm(create_attrs(vm_host: 'node-a', highly_available: 'true',
                                placement_path: 'C:\\Nope\\volume9'))
    end

    assert_includes error.message, 'cluster shared volume'
    assert_equal 0, cr.client.call_count(:new_scvmm_vm)
  end

  # A volume name inside another name is not the volume.
  def test_a_path_that_only_contains_a_volume_name_is_not_on_the_volume
    ['D:\\Volume1\\vm-1', 'C:\\ClusterStorage\\Volume10\\vm-1'].each do |path|
      cr = build_scvmm_cr
      cr.stubs(:scvmm_clouds).returns([cloud_row])
      cr.stubs(:scvmm_hosts).returns([clustered_host_row])
      cr.stubs(:scvmm_csvs).returns([{ cluster_name: 'cluster-1', name: 'C:\\ClusterStorage\\Volume1' }])

      assert_raises(ForemanHyperv::OperationRefused, path) do
        cr.create_vm(create_attrs(vm_host: 'node-a', highly_available: 'true', placement_path: path))
      end
    end
  end

  def test_a_host_in_a_nested_group_is_in_the_scope_of_the_parent_group
    cr = build_scvmm_cr(new_scvmm_vm: completed_answer)
    cr.stubs(:scvmm_host_groups).returns([{ id: GROUP_ID, name: 'All Hosts', path: 'All Hosts' },
                                          { id: 'child', name: 'Lab', path: 'All Hosts\\Lab' },
                                          { id: 'other', name: 'All Hosts 2', path: 'All Hosts 2' }])
    cr.stubs(:scvmm_hosts).returns([{ id: HOST_ID, name: 'node1', host_group_id: 'CHILD', host_cluster_id: CLUSTER_ID },
                                    { id: 'h2', name: 'node2', host_group_id: 'other', host_cluster_id: CLUSTER_ID }])
    scope = { cloud_id: nil, host_group_id: GROUP_ID }

    cr.create_vm(create_attrs(scope.merge(vm_host: 'node1', highly_available: 'true')))
    assert_equal 1, cr.client.call_count(:new_scvmm_vm)
    assert_equal ['node1'], cr.send(:scvmm_scope_hosts, scope).pluck(:name)
    assert_raises(ForemanHyperv::OperationRefused) { cr.create_vm(create_attrs(scope.merge(vm_host: 'node2'))) }
  end

  def test_the_create_rides_highly_available_and_owners_on_the_post_create_payload
    cr = build_scvmm_cr(new_scvmm_vm: completed_answer)
    cr.stubs(:scvmm_clouds).returns([cloud_row])
    cr.stubs(:scvmm_hosts).returns([clustered_host_row])
    t0 = Time.now.utc
    Time.stubs(:now).returns(t0)
    cr.stubs(:effective_scvmm_job_timeout).returns(1800)
    wait_input = { compute_resource_id: cr.id, job_id: JOB_ID, scvmm_id: SCVMM_ID, vm_name: 'vm-1',
                   deadline_at: t0.to_i + 1800, host_expected: false, start_after: false, interfaces: [],
                   post_create_payload: { cloud: CLOUD_ID, highly_available: true,
                                          preferred_owners: ['node-a'], existing_adapter_ids: [] } }
    ForemanTasks.expects(:async_task).with(ForemanHyperv::ScvmmJobWait, **wait_input)

    cr.create_vm(create_attrs(highly_available: 'true', preferred_owners: ['node-a']))
  end

  def test_dynamic_memory_rides_the_job_wait_and_finish_payload
    cr = build_scvmm_cr(
      new_scvmm_vm: completed_answer,
      get_scvmm_job: { id: JOB_ID, status: 'Completed' },
      get_scvmm_vm: { SCVMM_ID => { scvmm_id: SCVMM_ID, name: 'vm-1' } },
      finish_scvmm_vm: { vm: { id: VM_GUID }, network_adapters: [], steps: [], completed: true }
    )
    cr.stubs(:scvmm_clouds).returns([cloud_row])
    wait_input = nil
    ForemanTasks.expects(:async_task).with(ForemanHyperv::ScvmmJobWait) do |_klass, input|
      wait_input = input
      true
    end

    cr.create_vm(create_attrs(dynamic_memory_enabled: 'true',
                              memory_minimum: GIB, memory_maximum: 4 * GIB))

    payload = wait_input[:post_create_payload]
    assert_equal true, payload[:dynamic_memory_enabled]
    assert_equal 1024, payload[:memory_minimum]
    assert_equal 4096, payload[:memory_maximum]

    scope = stub('compute-resource-scope')
    scope.stubs(:find).returns(cr)
    ComputeResource.stubs(:unscoped).returns(scope)
    action = ForemanHyperv::ScvmmJobWait.allocate
    action.stubs(:input).returns(wait_input)
    action.stubs(:output).returns({})
    logger = stub('logger')
    logger.stubs(:warn)
    action.stubs(:action_logger).returns(logger)

    action.run

    kwargs = cr.client.last_kwargs(:finish_scvmm_vm)
    assert_equal true, kwargs[:dynamic_memory_enabled]
    assert_equal 1024, kwargs[:memory_minimum]
    assert_equal 4096, kwargs[:memory_maximum]
  end

  def test_the_create_refuses_duplicate_preferred_owners
    cr = build_scvmm_cr
    cr.stubs(:scvmm_clouds).returns([cloud_row])

    error = assert_raises(ForemanHyperv::OperationRefused) do
      cr.create_vm(create_attrs(preferred_owners: %w[node-a node-a]))
    end

    assert_includes error.message, 'more than once'
    assert_equal 0, cr.client.call_count(:new_scvmm_vm)
  end

  def test_the_create_refuses_preferred_owners_the_fabric_does_not_name
    cr = build_scvmm_cr
    cr.stubs(:scvmm_clouds).returns([cloud_row])

    error = assert_raises(ForemanHyperv::OperationRefused) do
      cr.create_vm(create_attrs(preferred_owners: ['node-z']))
    end

    assert_includes error.message, 'Preferred owners'
    assert_equal 0, cr.client.call_count(:new_scvmm_vm)
  end

  def test_the_save_carries_the_dynamic_memory_settings_on_an_off_machine
    cr = build_scvmm_cr(
      get_scvmm_vm: { VM_GUID => { id: VM_GUID, scvmm_id: SCVMM_ID, name: 'vm-1', state: :Off,
                                   dynamic_memory_enabled: false, memory_startup: 2 * 1024 * 1024 * 1024 } },
      set_scvmm_vm: { id: VM_GUID }
    )

    cr.save_vm(VM_GUID, dynamic_memory_enabled: 'true',
                        memory_minimum: 1 * 1024 * 1024 * 1024,
                        memory_maximum: 4 * 1024 * 1024 * 1024)

    kwargs = cr.client.last_kwargs(:set_scvmm_vm)
    assert_equal true, kwargs[:dynamic_memory_enabled]
    assert_equal 1024, kwargs[:memory_minimum]
    assert_equal 4096, kwargs[:memory_maximum]
  end

  def test_the_save_refuses_vm_off_settings_on_a_running_machine
    cr = build_scvmm_cr(
      get_scvmm_vm: { VM_GUID => { id: VM_GUID, scvmm_id: SCVMM_ID, name: 'vm-1', state: :Running,
                                   dynamic_memory_enabled: false, memory_startup: 2 * 1024 * 1024 * 1024 } }
    )

    error = assert_raises(ForemanHyperv::OperationRefused) do
      cr.save_vm(VM_GUID, dynamic_memory_enabled: 'true',
                          memory_minimum: 1 * 1024 * 1024 * 1024,
                          memory_maximum: 4 * 1024 * 1024 * 1024)
    end

    assert_includes error.message, 'dynamic_memory_enabled'
    assert_equal 0, cr.client.call_count(:set_scvmm_vm)
  end

  def test_the_save_carries_reordered_preferred_owners_verbatim
    cr = build_scvmm_cr(
      get_scvmm_vm: { VM_GUID => { id: VM_GUID, scvmm_id: SCVMM_ID, name: 'vm-1', state: :Off,
                                   host_cluster_name: 'cluster-1',
                                   preferred_owners: %w[node-b node-a] } },
      set_scvmm_vm: { id: VM_GUID }
    )
    cr.stubs(:scvmm_clusters).returns([{ id: CLUSTER_ID, name: 'cluster-1' }])
    cr.stubs(:scvmm_hosts).returns([clustered_host_row(name: 'node-a'),
                                    clustered_host_row(name: 'node-b')])

    cr.save_vm(VM_GUID, preferred_owners: %w[node-a node-b])

    assert_equal %w[node-a node-b], cr.client.last_kwargs(:set_scvmm_vm)[:preferred_owners],
                 'the failover priority order rides verbatim — never sorted'
  end

  def test_the_save_leaves_an_unchanged_owner_list_absent
    cr = build_scvmm_cr(
      get_scvmm_vm: { VM_GUID => { id: VM_GUID, scvmm_id: SCVMM_ID, name: 'vm-1', state: :Off,
                                   host_cluster_name: 'cluster-1',
                                   preferred_owners: ['node-a'] } }
    )
    cr.stubs(:scvmm_clusters).returns([{ id: CLUSTER_ID, name: 'cluster-1' }])
    cr.stubs(:scvmm_hosts).returns([clustered_host_row])

    cr.save_vm(VM_GUID, preferred_owners: ['node-a'])

    assert_equal 0, cr.client.call_count(:set_scvmm_vm), 'an unchanged list rides no write'
  end

  def test_the_save_refuses_to_clear_the_owner_list
    cr = build_scvmm_cr(
      get_scvmm_vm: { VM_GUID => { id: VM_GUID, scvmm_id: SCVMM_ID, name: 'vm-1', state: :Off,
                                   host_cluster_name: 'cluster-1',
                                   preferred_owners: ['node-a'] } }
    )

    error = assert_raises(ForemanHyperv::OperationRefused) { cr.save_vm(VM_GUID, preferred_owners: ['']) }

    assert_includes error.message, 'VMM console'
    assert_equal 0, cr.client.call_count(:set_scvmm_vm)
  end

  def test_the_save_refuses_preferred_owners_outside_the_machines_cluster
    cr = build_scvmm_cr(
      get_scvmm_vm: { VM_GUID => { id: VM_GUID, scvmm_id: SCVMM_ID, name: 'vm-1', state: :Off,
                                   host_cluster_name: 'cluster-1' } }
    )
    cr.stubs(:scvmm_clusters).returns([{ id: CLUSTER_ID, name: 'cluster-1' },
                                       { id: 'other-cluster-id', name: 'cluster-2' }])
    cr.stubs(:scvmm_hosts).returns([clustered_host_row(name: 'node-a'),
                                    clustered_host_row(name: 'node-x', cluster_id: 'other-cluster-id')])

    error = assert_raises(ForemanHyperv::OperationRefused) { cr.save_vm(VM_GUID, preferred_owners: ['node-x']) }

    assert_includes error.message, 'Preferred owners'
    assert_equal 0, cr.client.call_count(:set_scvmm_vm)
  end

  def test_the_save_refuses_highly_available_on_a_standalone_machine
    cr = build_scvmm_cr(
      get_scvmm_vm: { VM_GUID => { id: VM_GUID, scvmm_id: SCVMM_ID, name: 'vm-1', state: :Off,
                                   host_cluster_name: nil } }
    )

    error = assert_raises(ForemanHyperv::OperationRefused) { cr.save_vm(VM_GUID, highly_available: 'true') }

    assert_includes error.message, 'failover cluster'
    assert_equal 0, cr.client.call_count(:set_scvmm_vm)
  end

  def test_the_save_refuses_dynamic_memory_out_of_bounds_on_an_off_machine
    cr = build_scvmm_cr(
      get_scvmm_vm: { VM_GUID => { id: VM_GUID, scvmm_id: SCVMM_ID, name: 'vm-1', state: :Off,
                                   dynamic_memory_enabled: true, memory_startup: 2 * 1024 * 1024 * 1024,
                                   memory_minimum: 3 * 1024 * 1024 * 1024,
                                   memory_maximum: 4 * 1024 * 1024 * 1024 } }
    )

    error = assert_raises(ForemanHyperv::OperationRefused) do
      cr.save_vm(VM_GUID, dynamic_memory_enabled: 'true', memory_startup: 2 * 1024 * 1024 * 1024)
    end

    assert_includes error.message, 'Dynamic memory'
    assert_equal 0, cr.client.call_count(:set_scvmm_vm)
  end

  def test_the_finisher_carries_the_post_create_settings
    # The row carries no VMId: the finisher's identity reconcile finds no
    # machine to correct and the finish payload rides straight through.
    cr = build_scvmm_cr(
      get_scvmm_vm: { SCVMM_ID => { scvmm_id: SCVMM_ID, name: 'vm-1' } },
      finish_scvmm_vm: { vm: { id: VM_GUID }, network_adapters: [], steps: [], completed: true }
    )

    finish(cr, start_after: false,
               settings: { cloud: CLOUD_ID, highly_available: true, preferred_owners: ['node-a'] })

    kwargs = cr.client.last_kwargs(:finish_scvmm_vm)
    assert_equal CLOUD_ID, kwargs[:cloud]
    assert_equal true, kwargs[:highly_available]
    assert_equal ['node-a'], kwargs[:preferred_owners]
  end

  # The finisher's call form, pinned in one place: the frozen identity plus
  # the finisher's own needs (deferred power, NIC map, host expectation).
  def finish(cr, start_after:, host_expected: false, interfaces: [], settings: {})
    Rails.cache.delete(cr.scvmm_job_completion.ready_key(SCVMM_ID))
    ForemanHyperv::ScvmmJobCompletion.new(cr).finish(
      SCVMM_ID,
      start_after: start_after,
      interfaces: interfaces,
      host_expected: host_expected,
      vm_name: 'vm-1',
      settings: settings
    )
  end

  # ---- the finisher's ONE call + NIC reconciliation -------------------------------

  # The create's pool grant rides the finisher's ONE call: the payload's
  # adapter row names the pool, the machine's two identities ride as the
  # frozen hint plus the materialized VMId, and the grant itself is fog's
  # idempotent step — no separate grant call rides the finisher anymore.
  def test_the_finisher_rides_the_deferred_pool_grant_on_the_finish_call
    cr = build_scvmm_cr(
      get_scvmm_vm: { SCVMM_ID => { id: VM_GUID, scvmm_id: SCVMM_ID, name: 'vm-1' } }
    )
    cr.stubs(:sleep)
    relation = mock('relation')
    relation.stubs(:first).returns(nil)
    Host::Managed.stubs(:where).returns(relation)

    assert_equal VM_GUID, finish(cr, start_after: false,
                                     interfaces: [{ vm_network_id: NETWORK_ID, mac_address_pool_id: 'pool-1' }])

    kwargs = cr.client.last_kwargs(:finish_scvmm_vm)
    assert_equal VM_GUID, kwargs[:id]
    assert_equal SCVMM_ID, kwargs[:scvmm_id]
    assert_equal 'pool-1', kwargs[:network_adapters].first[:mac_address_pool]
    assert_equal 1, cr.client.call_count(:finish_scvmm_vm), 'ONE finish call lands every deferred write'
    %i[edit_scvmm_vm_devices set_scvmm_vm].each do |verb|
      assert_equal 0, cr.client.call_count(verb), "the finisher's idempotent step replaces #{verb}"
    end
  end

  def test_the_finisher_maps_verified_adapters_onto_the_host_interfaces
    # All three wire spellings normalize to Foreman's canonical colon form.
    ['00155D0A0B0C', '00-15-5D-0A-0B-0C', '00:15:5D:0A:0B:0C'].each do |raw|
      cr = build_scvmm_cr(
        get_scvmm_vm: { SCVMM_ID => { id: VM_GUID, scvmm_id: SCVMM_ID, name: 'vm-1' } },
        finish_scvmm_vm: { vm: { id: VM_GUID },
                           network_adapters: [{ id: 'adapter-1', mac_address: raw }],
                           steps: [], completed: true }
      )
      nic = mock('nic')
      nic.stubs(:physical?).returns(true)
      nic.stubs(:compute_attributes).returns(nil)
      nic.stubs(:mac).returns(nil)
      nic.expects(:compute_attributes=).with({ 'identity' => 'adapter-1' })
      nic.expects(:mac=).with('00:15:5d:0a:0b:0c')
      nic.expects(:save!)
      host = mock('host')
      host.stubs(:uuid).returns(VM_GUID)
      host.stubs(:interfaces).returns([nic])
      Host::Managed.stubs(:where).returns(mock('relation', first: host))

      assert_equal VM_GUID, finish(cr, start_after: false)
    end
  end

  # A powered-off dynamic-MAC adapter reports nil, "", or all-zero: writing
  # that onto the NIC clobbers its MAC or aborts the finish before power-on.
  # The guard preserves the MAC; only the identity rides the row, and the
  # still reaches power-on.
  def test_a_blank_or_all_zero_adapter_mac_preserves_the_nic_mac
    [nil, '', '00:00:00:00:00:00'].each do |raw|
      cr = build_scvmm_cr(
        start_scvmm_vm: { started: true },
        get_scvmm_vm: { SCVMM_ID => { id: VM_GUID, scvmm_id: SCVMM_ID, name: 'vm-1' } },
        finish_scvmm_vm: { vm: { id: VM_GUID },
                           network_adapters: [{ id: 'adapter-1', mac_address: raw }],
                           steps: [], completed: true }
      )
      nic = mock('nic')
      nic.stubs(:physical?).returns(true)
      nic.stubs(:compute_attributes).returns(nil)
      nic.stubs(:mac).returns(nil)
      nic.expects(:compute_attributes=).with({ 'identity' => 'adapter-1' })
      nic.expects(:mac=).never
      nic.expects(:save!)
      host = mock('host')
      host.stubs(:uuid).returns(VM_GUID)
      host.stubs(:interfaces).returns([nic])
      Host::Managed.stubs(:where).returns(mock('relation', first: host))

      assert_equal VM_GUID, finish(cr, start_after: true)
      assert_equal 1, cr.client.call_count(:start_scvmm_vm),
                   'the finish must reach power-on even when the adapter MAC was blank'
    end
  end

  def test_a_nic_less_template_reconciles_cleanly_and_powers_on
    cr = build_scvmm_cr(
      start_scvmm_vm: { started: true },
      get_scvmm_vm: { SCVMM_ID => { id: VM_GUID, scvmm_id: SCVMM_ID, name: 'vm-1' } },
      finish_scvmm_vm: { vm: { id: VM_GUID }, network_adapters: [], steps: [], completed: true }
    )
    nic = mock('nic')
    nic.stubs(:physical?).returns(true)
    host = mock('host')
    host.stubs(:uuid).returns(VM_GUID)
    host.stubs(:interfaces).returns([nic])
    Host::Managed.stubs(:where).returns(mock('relation', first: host))

    assert_equal VM_GUID, finish(cr, start_after: true)
    assert_equal 1, cr.client.call_count(:start_scvmm_vm)
  end
end
