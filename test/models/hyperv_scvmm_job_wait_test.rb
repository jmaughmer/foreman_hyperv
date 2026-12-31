# frozen_string_literal: true

require 'test_helper'
require 'active_support/test_case'

# The Dynflow shell around the job wait: plan_self puts the RUN step in the
# plan, Polling suspends between reads, and the run closes its clients. The
# compute side is a recording double with the completion object's arguments.
ENV['RAILS_ENV'] = 'test'
unless defined?(FOREMAN_BOOT)
  FOREMAN_BOOT = [
    File.expand_path('../../config/environment.rb', __dir__),
    File.expand_path('../../../config/environment.rb', __dir__),
    File.expand_path('../../../../config/environment.rb', __dir__)
  ].find { |path| File.exist?(path) }
end
require FOREMAN_BOOT if FOREMAN_BOOT && !(defined?(Rails) && Rails.application)

# A single job answer repeats; an Array queues answers and an Exception raises.
class ScvmmWaitClientDouble
  def initialize(job_answer)
    @job_answer = job_answer
  end

  def get_scvmm_job(**_kwargs)
    answer = @job_answer
    answer = answer.shift if answer.is_a?(Array)
    raise answer if answer.is_a?(Exception)

    answer
  end
end

# Records the finisher, marker, host check, and job poll with their arguments.
class ScvmmWaitComputeDouble
  attr_reader :calls, :client

  def initialize(job_answer:, host: nil, read_ready: nil, finish: nil, error_details: 'sanitized detail')
    @client = ScvmmWaitClientDouble.new(job_answer)
    @host = host
    @read_ready = read_ready
    @finish = finish
    @error_details = error_details
    @calls = []
  end

  def host_for_wait(scvmm_id)
    @calls << [:host_for_wait, scvmm_id]
    @host
  end

  def error_details(job)
    @calls << [:error_details, job]
    @error_details
  end

  def fail(scvmm_id, error:, job_id: nil)
    @calls << [:write_failed, scvmm_id, error, job_id]
  end

  def finish(scvmm_id, start_after:, interfaces:, host_expected:, vm_name:, job_id: nil, settings: {})
    return @read_ready['vm_id'] if @read_ready.is_a?(Hash) && @read_ready['state'] == 'ready'

    @calls << [:finish_job_wait, scvmm_id, { start_after: start_after, interfaces: interfaces,
                                             host_expected: host_expected, vm_name: vm_name,
                                             job_id: job_id, settings: settings }]
    @calls << [:write_ready, scvmm_id, @finish] if @finish
    @finish
  end

  def poll_job(job_id)
    @calls << [:poll_job, job_id]
    answer = @client.get_scvmm_job(id: job_id)
    return { status: nil } unless answer.is_a?(Hash)

    { status: answer[:status].to_s, job: answer }
  rescue Fog::Errors::NotFound
    { gone: true }
  rescue StandardError => e
    yield e if block_given?
    { status: nil }
  end

  def calls_for(name)
    calls.select { |call| call.first == name }
  end
end

class HypervScvmmJobWaitTest < ActiveSupport::TestCase
  alias assert_not refute

  SCVMM_ID = '0f9e8d7c-6b5a-4938-2c1b-0a9f8e7d6c5b'
  JOB_ID = '2f3a4b5c-6d7e-4f80-91a2-b3c4d5e6f708'
  VM_ID = '9a8b7c6d-5e4f-4031-8273-6c5b4a9d8e7f'
  VM_NAME = 'web01.example.com'

  def setup
    unless FOREMAN_BOOT || (defined?(Rails) && Rails.application)
      skip 'Needs a booted Foreman (rake test:plugins): these cover the SCVMM job wait.'
    end
    begin
      require 'mocha/minitest'
    rescue LoadError
      skip 'mocha is not available outside the Foreman bundle.'
    end
  end

  def build_action(output: {}, **input_overrides)
    action = ForemanHyperv::ScvmmJobWait.allocate
    input = { compute_resource_id: 7, job_id: JOB_ID, scvmm_id: SCVMM_ID, vm_name: VM_NAME,
              deadline_at: Time.now.to_i + 1800, host_expected: false, start_after: true,
              interfaces: [] }.merge(input_overrides)
    action.stubs(:input).returns(input)
    action.stubs(:output).returns(output)
    # The run's warn path rides the world's logger; the unit action has no world.
    logger = mock('logger')
    logger.stubs(:warn)
    action.stubs(:action_logger).returns(logger)
    action
  end

  # The resource scope answers EVERY find from one memoized resource: the
  # action's per-tick memo makes it one find per execution, and a tick that
  # resumes or finishes reads the same memo. (The hash form of mock(name, ...)
  # is an exactly-once EXPECTATION — the unbounded form is the stub.)
  def with_compute(compute)
    scope = mock('scope')
    scope.stubs(:find).returns(compute)
    ::ComputeResource.stubs(:unscoped).returns(scope)
    ForemanHyperv::ScvmmJobCompletion.stubs(:new).with(compute).returns(compute)
    compute
  end

  # ---- the plan's shape ------------------------------------------------------------

  def test_plan_puts_a_run_step_in_the_plan_with_the_frozen_input
    action = ForemanHyperv::ScvmmJobWait.allocate
    args = { compute_resource_id: 7, job_id: JOB_ID, scvmm_id: SCVMM_ID, vm_name: VM_NAME,
             deadline_at: 1_800_000, host_expected: true, start_after: false,
             interfaces: [{ mac_address_pool_id: 'pool-1' }], post_create_payload: nil }
    action.expects(:plan_self).with(args)

    action.plan(args)
  end

  def test_the_humanized_names_describe_the_wait
    action = build_action

    assert_match(/SCVMM/, action.humanized_name)
    assert_includes action.humanized_input, JOB_ID
    assert_includes action.humanized_input, '7'
  end

  # ---- the polling contract ---------------------------------------------------------

  def test_the_poll_intervals_are_the_spaced_ladder
    action = build_action

    assert_equal [5, 5, 10, 10, 15, 15, 30], action.poll_intervals
    assert_equal 1, action.attempts_before_next_interval
    # One tick per interval step: the ladder IS the schedule (a two-minute
    # create rides the frequent ticks; a long one settles at the 30 s cap).
    assert_equal 5, action.poll_interval
    action.output[:poll_attempts] = { total: 6, failed: 0 }
    assert_equal 30, action.poll_interval
  end

  def test_done_tracks_the_terminal_states
    action = build_action
    assert_not action.done?, 'no task yet is not done'

    %w[ready_to_finish failed timed_out].each do |state|
      action.output[:task] = { 'state' => state }
      assert action.done?, "#{state} is terminal"
    end

    action.output[:task] = { 'state' => 'running' }
    assert_not action.done?, 'a running wait is not done'
  end

  # ---- the state machine ------------------------------------------------------------

  def test_a_terminal_success_marks_the_wait_ready_and_finishes_once
    action = build_action(start_after: true)
    compute = with_compute(ScvmmWaitComputeDouble.new(
                             job_answer: { id: JOB_ID, status: 'Completed' }, finish: VM_ID
                           ))

    action.run

    assert_equal 'ready_to_finish', action.external_task['state']
    finish = compute.calls_for(:finish_job_wait).first
    assert_equal SCVMM_ID, finish[1]
    assert_equal true, finish[2][:start_after]
    assert_equal JOB_ID, finish[2][:job_id]
    assert_equal [], finish[2][:interfaces]
    assert_equal false, finish[2][:host_expected]
    assert_equal VM_NAME, finish[2][:vm_name]
    assert_empty finish[2][:settings], 'no post-create settings named: nothing rides the finisher'
    write = compute.calls_for(:write_ready).first
    assert_equal [SCVMM_ID, VM_ID], write[1..2]
  end

  def test_every_job_wait_failure_state_requires_failed_marker_persistence
    failures = [
      ->(action) { action.send(:failure_state, { status: 'Failed', job: {} }) },
      ->(action) { action.send(:job_missing_state) },
      ->(action) { action.send(:host_missing_state, 3) },
      ->(action) { action.send(:timed_out_state) }
    ]

    failures.each do |failure|
      action = build_action
      compute = with_compute(ScvmmWaitComputeDouble.new(
                               job_answer: { id: JOB_ID, status: 'Running' }
                             ))
      compute.stubs(:fail).returns(false)

      assert_raises(Foreman::Exception) { failure.call(action) }
    end
  end

  def test_a_terminal_write_failure_fails_the_wait
    action = build_action
    compute = with_compute(ScvmmWaitComputeDouble.new(
                             job_answer: { id: JOB_ID, status: 'Completed' }
                           ))
    compute.stubs(:finish).raises(Foreman::Exception, 'terminal marker write failed')

    error = assert_raises(Foreman::Exception) { action.run }

    assert_includes error.message, 'terminal marker write failed'
  end

  # The post-create settings ride the payload: the cloud the create rates with
  # but cannot assign, the HA ask, and the ordered preferred owners — the
  # finisher's Set- step carries them. The read is key-indifferent, so either
  # spelling the plan's serialization answers resolves to the same ask.
  def test_the_chosen_cloud_rides_the_finishers_call
    action = build_action(post_create_payload: { cloud: 'cloud-1' })
    compute = with_compute(ScvmmWaitComputeDouble.new(
                             job_answer: { id: JOB_ID, status: 'Completed' }, finish: VM_ID
                           ))

    action.run

    finish = compute.calls_for(:finish_job_wait).first
    assert_equal 'cloud-1', finish[2][:settings][:cloud]
  end

  def test_the_cloud_rides_either_key_spelling_after_serialization
    action = build_action(post_create_payload: { 'cloud' => 'cloud-2' })
    compute = with_compute(ScvmmWaitComputeDouble.new(
                             job_answer: { id: JOB_ID, status: 'Completed' }, finish: VM_ID
                           ))

    action.run

    finish = compute.calls_for(:finish_job_wait).first
    assert_equal 'cloud-2', finish[2][:settings][:cloud]
  end

  def test_the_ha_ask_and_ordered_owners_ride_the_finishers_call
    action = build_action(post_create_payload: { highly_available: true,
                                                 preferred_owners: %w[node-b node-a] })
    compute = with_compute(ScvmmWaitComputeDouble.new(
                             job_answer: { id: JOB_ID, status: 'Completed' }, finish: VM_ID
                           ))

    action.run

    settings = compute.calls_for(:finish_job_wait).first[2][:settings]
    assert_equal true, settings[:highly_available]
    assert_equal %w[node-b node-a], settings[:preferred_owners],
                 'the failover priority order rides verbatim — never sorted'
  end

  def test_the_tpm_ask_rides_the_finishers_call
    action = build_action(post_create_payload: { tpm_enabled: true })
    compute = with_compute(ScvmmWaitComputeDouble.new(
                             job_answer: { id: JOB_ID, status: 'Completed' }, finish: VM_ID
                           ))

    action.run

    settings = compute.calls_for(:finish_job_wait).first[2][:settings]
    assert_equal true, settings[:tpm_enabled]
  end

  def test_placement_and_mac_payload_survive_serialization
    payload = {
      'host_group' => 'group-1', 'default_mac_pool' => 'pool-1',
      'avoid_macs' => ['00:16:d3:cc:00:1a'], 'existing_adapter_ids' => ['template-adapter']
    }
    action = build_action(post_create_payload: payload)
    compute = with_compute(ScvmmWaitComputeDouble.new(
                             job_answer: { id: JOB_ID, status: 'Completed' }, finish: VM_ID
                           ))

    action.run

    settings = compute.calls_for(:finish_job_wait).first[2][:settings]
    assert_equal 'group-1', settings[:host_group]
    assert_equal 'pool-1', settings[:default_mac_pool]
    assert_equal ['00:16:d3:cc:00:1a'], settings[:avoid_macs]
    assert_equal ['template-adapter'], settings[:existing_adapter_ids]
  end

  def test_a_succeed_with_info_job_is_a_terminal_success
    action = build_action
    with_compute(ScvmmWaitComputeDouble.new(
                   job_answer: { id: JOB_ID, status: 'SucceedWithInfo' },
                   read_ready: { 'state' => 'ready' }
                 ))

    action.run

    assert_equal 'ready_to_finish', action.external_task['state']
  end

  def test_a_resumed_action_finds_the_marker_written_and_reconciles_nothing
    action = build_action(output: { task: { 'state' => 'running' } })
    compute = with_compute(ScvmmWaitComputeDouble.new(
                             job_answer: { id: JOB_ID, status: 'Completed' },
                             read_ready: { 'state' => 'ready', 'vm_id' => VM_ID }
                           ))

    action.run

    assert_equal 'ready_to_finish', action.external_task['state']
    assert_empty compute.calls_for(:finish_job_wait),
                 'a resumed wait that already reconciled reconciles nothing twice'
  end

  def test_a_failed_job_fails_the_wait_with_the_jobs_own_detail
    action = build_action
    compute = with_compute(ScvmmWaitComputeDouble.new(
                             job_answer: { id: JOB_ID, status: 'Failed', error_message: 'The operation was canceled' },
                             error_details: 'code 0x80004005; The operation was canceled'
                           ))

    error = assert_raises(Foreman::Exception) { action.run }

    assert_includes error.message, 'The operation was canceled'
    assert_equal 'failed', action.external_task['state']
    assert_equal 'job_failed', action.external_task['reason']
    assert_empty compute.calls_for(:finish_job_wait), 'a terminal failure never starts the finish/power path'
    write = compute.calls_for(:write_failed).first
    assert_equal SCVMM_ID, write[1]
    assert_includes write[2], '0x80004005'
    assert_equal JOB_ID, write[3]
  end

  def test_a_canceled_job_is_terminal_and_fails_the_wait
    action = build_action
    with_compute(ScvmmWaitComputeDouble.new(
                   job_answer: { id: JOB_ID, status: 'Canceled' }
                 ))

    assert_raises(Foreman::Exception) { action.run }

    assert_equal 'job_failed', action.external_task['reason']
  end

  def test_a_job_that_is_gone_fails_the_wait_at_once
    action = build_action
    with_compute(ScvmmWaitComputeDouble.new(job_answer: Fog::Errors::NotFound.new('gone')))

    assert_raises(Foreman::Exception) { action.run }

    assert_equal 'failed', action.external_task['state']
    assert_equal 'job_missing', action.external_task['reason']
  end

  def test_a_host_create_waits_for_its_committed_row_then_fails_rather_than_power_an_orphan
    action = build_action(host_expected: true)
    compute = with_compute(ScvmmWaitComputeDouble.new(
                             job_answer: { id: JOB_ID, status: 'Completed' }
                           ))
    action.stubs(:suspend_and_ping)

    action.run
    action.run
    assert_equal 'running', action.external_task['state']
    assert_equal 2, action.external_task['host_miss_ticks']

    assert_raises(Foreman::Exception) { action.run }
    assert_equal 'host_missing', action.external_task['reason']
    write = compute.calls_for(:write_failed).first
    assert_includes write[2], VM_NAME, 'the failure names the machine'
  end

  def test_a_host_create_whose_row_commits_goes_ready
    action = build_action(host_expected: true)
    compute = with_compute(ScvmmWaitComputeDouble.new(
                             job_answer: { id: JOB_ID, status: 'Completed' }, host: stub('host'),
                             read_ready: { 'state' => 'ready' }
                           ))

    action.run

    assert_equal 'ready_to_finish', action.external_task['state']
    assert_empty compute.calls_for(:finish_job_wait)
  end

  def test_the_deadline_fails_the_wait_cleanly_rather_than_reporting_indeterminate
    action = build_action(deadline_at: Time.now.to_i - 1)
    compute = with_compute(ScvmmWaitComputeDouble.new(
                             job_answer: { id: JOB_ID, status: 'Running' }
                           ))

    assert_raises(Foreman::Exception) { action.run }

    assert_equal 'timed_out', action.external_task['state']
    assert_empty compute.calls_for(:write_ready), 'a timeout never reads as ready'
  end

  def test_a_read_that_cannot_answer_keeps_the_wait_polling
    action = build_action
    with_compute(ScvmmWaitComputeDouble.new(
                   job_answer: [Fog::Hyperv::Errors::ServiceError.new('the wire dropped'),
                                { id: JOB_ID, status: 'Completed' }]
                 ))
    action.stubs(:suspend_and_ping)

    action.run

    assert_equal 'running', action.external_task['state'], 'one unreachable read proves nothing'
  end

  # ---- the run's hygiene ------------------------------------------------------------

  def test_one_dial_per_tick_the_resource_is_found_once_per_execution
    action = build_action
    scope = mock('scope')
    compute = ScvmmWaitComputeDouble.new(
      job_answer: { id: JOB_ID, status: 'Completed' }, finish: VM_ID
    )
    scope.expects(:find).once.returns(compute)
    ::ComputeResource.stubs(:unscoped).returns(scope)
    ForemanHyperv::ScvmmJobCompletion.stubs(:new).with(compute).returns(compute)

    action.run

    assert_equal 'ready_to_finish', action.external_task['state'],
                 'the whole tick rides one resource — one session, not one per read'
  end

  def test_the_clients_close_even_when_the_wait_raises
    action = build_action
    with_compute(ScvmmWaitComputeDouble.new(
                   job_answer: { id: JOB_ID, status: 'Completed' }
                 ))
    ForemanHyperv::ClientRegistry.expects(:close_all)
    action.stubs(:poll_job_state).raises(Foreman::Exception, 'the job failed')

    assert_raises(Foreman::Exception) { action.run }
  end
end
