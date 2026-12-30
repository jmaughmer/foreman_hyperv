# frozen_string_literal: true

require 'test_helper'
require 'active_support/test_case'
require_relative '../support/fake_cache_store'
require_relative '../support/ride_claims'

# The transfer task in a real Dynflow world with one worker: it must not hold the worker while
# the machine is created, because the task that finishes the machine needs it.
class HypervBootdiskPullTaskTest < ActiveSupport::TestCase
  include TestSupport::RideClaims

  SCVMM_ID = '2b7d9e01-4c6a-4f88-9d21-0a5c3e7f6b42'
  TIMEOUT = 20

  # Both tasks ask this one: the transfer whether it may start, the job wait for its job.
  class Machine
    attr_reader :log

    def initialize(looks_before_ready)
      @looks_before_ready = looks_before_ready
      @log = Queue.new
    end

    def bootdisk_wait_state(key, _token, _last)
      log << "look #{key}"
      { 'state' => @ready ? 'ended' : 'waiting' }
    end

    def bootdisk_finish_pull(key, _token)
      log << "transfer #{key}"
      true
    end

    def poll_job(_job_id)
      { status: (@looks_before_ready -= 1).negative? ? 'Completed' : 'Running' }
    end

    def finish(_scvmm_id, **)
      log << 'finish'
      @ready = true
    end

    def ready!
      @ready = true
    end

    def entries
      Array.new(log.size) { log.pop }
    end
  end

  def setup
    ForemanHyperv::BootdiskPull.any_instance.stubs(:poll_interval).returns(0.05)
    ForemanHyperv::ScvmmJobWait.any_instance.stubs(:poll_interval).returns(0.05)
  end

  # No validity check and no automatic start, so this world leaves the plans of others alone.
  def with_one_worker
    config = Dynflow::Config.new
    config.pool_size = 1
    config.persistence_adapter = ForemanTasks.dynflow.world.persistence.adapter
    config.logger_adapter = ForemanTasks.dynflow.world.logger_adapter
    config.delayed_executor = nil
    config.auto_validity_check = config.auto_execute = config.auto_terminate = config.exit_on_terminate = false
    world = Dynflow::World.new(config)
    yield world
  ensure
    world&.terminate&.wait(TIMEOUT)
  end

  def serve(machine)
    ::ComputeResource.stubs(:unscoped).returns(stub(find: machine))
    ForemanHyperv::ScvmmJobCompletion.stubs(:new).returns(machine)
  end

  def wait_until
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + TIMEOUT
    sleep 0.02 until yield || Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline
  end

  test 'two transfers and the job wait they depend on all finish with one worker' do
    machine = Machine.new(3)
    serve(machine)

    with_one_worker do |world|
      plans = %w[one two].map { |key| world.plan(ForemanHyperv::BootdiskPull, 7, key, 'token') }
      plans << world.plan(ForemanHyperv::ScvmmJobWait, compute_resource_id: 7, job_id: 'job-1', scvmm_id: SCVMM_ID,
                                                       vm_name: 'vm-1', deadline_at: Time.now.to_i + 600,
                                                       host_expected: false, start_after: false, interfaces: [])
      done = plans.map { |plan| world.execute(plan.id) }

      done.each { |future| assert_equal :success, future.value!(TIMEOUT)&.result }
    end

    log = machine.entries
    assert_equal ['transfer one', 'transfer two'], log.grep(/transfer/).sort, 'each transfer runs once'
    assert_equal ['look one', 'look two'], log.take(log.index('finish')).uniq.sort,
                 'both looked before the machine was finished, and neither started'
  end

  test 'a waiting transfer is suspended, and its claim still counts as live' do
    machine = Machine.new(0)
    serve(machine)

    with_one_worker do |world|
      plan = world.plan(ForemanHyperv::BootdiskPull, 7, 'one', 'token')
      done = world.execute(plan.id)
      suspended = nil
      wait_until do
        suspended = world.persistence.load_execution_plan(plan.id)
        suspended.steps_in_state(:suspended).any?
      end

      assert_equal 1, suspended.steps_in_state(:suspended).size
      # Foreman stores the state of the plan as the state of the task.
      assert_claim_is_live_in(suspended.state.to_s)

      machine.ready!
      assert_equal :success, done.value!(TIMEOUT)&.result
    end
  end

  def test_plan_freezes_the_pending_job_identity_and_deadline_in_the_task_input
    deadline = Time.now.to_i + 600
    ticket = { scvmm_id: SCVMM_ID, vm_id: SCVMM_ID }
    ride = stub
    ride.stubs(:claimed).returns(ticket)
    ride.stubs(:canonical_id).returns(SCVMM_ID)
    marker = { 'state' => 'pending', 'job_id' => 'job-new', 'deadline_at' => deadline }
    completion = stub(marker_snapshot: marker)
    resource = stub(scvmm_management?: true, bootdisk_ride: ride, scvmm_job_completion: completion)
    ::ComputeResource.stubs(:unscoped).returns(stub(find: resource))
    action = ForemanHyperv::BootdiskPull.allocate

    action.expects(:plan_self).with(cr_id: 7, ticket_key: 'key', claim_token: 'token',
                                    deadline_at: deadline, job_id: 'job-new')

    action.plan(7, 'key', 'token')
  end

  def test_plan_captures_terminal_job_identity_after_handoff
    ticket = { scvmm_id: SCVMM_ID, vm_id: SCVMM_ID }
    ride = stub
    ride.stubs(:claimed).returns(ticket)
    ride.stubs(:canonical_id).returns(SCVMM_ID)
    completion = stub(marker_snapshot: { 'state' => 'failed', 'job_id' => 'job-new', 'error' => 'failed' })
    resource = stub(scvmm_management?: true, bootdisk_ride: ride, scvmm_job_completion: completion)
    ::ComputeResource.stubs(:unscoped).returns(stub(find: resource))
    action = ForemanHyperv::BootdiskPull.allocate

    action.expects(:plan_self).with(cr_id: 7, ticket_key: 'key', claim_token: 'token', job_id: 'job-new')

    action.plan(7, 'key', 'token')
  end

  def test_plan_does_not_capture_the_handoffs_stale_terminal_identity
    ticket = { scvmm_id: SCVMM_ID, vm_id: SCVMM_ID,
               handoff_terminal: { 'state' => 'failed', 'job_id' => 'job-old' } }
    ride = stub
    ride.stubs(:claimed).returns(ticket)
    ride.stubs(:canonical_id).returns(SCVMM_ID)
    completion = stub(marker_snapshot: { 'state' => 'failed', 'job_id' => 'job-old', 'error' => 'failed' })
    resource = stub(scvmm_management?: true, bootdisk_ride: ride, scvmm_job_completion: completion)
    ::ComputeResource.stubs(:unscoped).returns(stub(find: resource))
    action = ForemanHyperv::BootdiskPull.allocate

    action.expects(:plan_self).with(cr_id: 7, ticket_key: 'key', claim_token: 'token')

    action.plan(7, 'key', 'token')
  end

  def test_plan_keeps_the_explicit_create_job_identity
    ticket_deadline = Time.now.to_i + 600
    ticket = { scvmm_id: SCVMM_ID, vm_id: SCVMM_ID, job_id: 'job-create', deadline_at: ticket_deadline }
    ride = stub
    ride.stubs(:claimed).returns(ticket)
    ride.stubs(:canonical_id).returns(SCVMM_ID)
    completion = stub(marker_snapshot: { 'state' => 'failed', 'job_id' => 'job-old', 'error' => 'old' })
    resource = stub(scvmm_management?: true, bootdisk_ride: ride, scvmm_job_completion: completion)
    ::ComputeResource.stubs(:unscoped).returns(stub(find: resource))
    action = ForemanHyperv::BootdiskPull.allocate

    action.expects(:plan_self).with(cr_id: 7, ticket_key: 'key', claim_token: 'token',
                                    deadline_at: ticket_deadline, job_id: 'job-create')

    action.plan(7, 'key', 'token')
  end

  def test_plan_uses_one_marker_snapshot_when_the_marker_is_replaced
    first_deadline = Time.now.to_i + 600
    second_deadline = Time.now.to_i + 900
    first = { 'state' => 'pending', 'job_id' => 'job-old', 'deadline_at' => first_deadline }
    second = { 'state' => 'pending', 'job_id' => 'job-new', 'deadline_at' => second_deadline }
    ticket = { scvmm_id: SCVMM_ID, vm_id: SCVMM_ID }
    ride = stub
    ride.stubs(:claimed).returns(ticket)
    ride.stubs(:canonical_id).returns(SCVMM_ID)
    completion = ForemanHyperv::ScvmmJobCompletion.allocate
    completion.stubs(:read_ready).returns(first, second)
    resource = stub(scvmm_management?: true, bootdisk_ride: ride, scvmm_job_completion: completion)
    ::ComputeResource.stubs(:unscoped).returns(stub(find: resource))
    action = ForemanHyperv::BootdiskPull.allocate

    action.expects(:plan_self).with(cr_id: 7, ticket_key: 'key', claim_token: 'token',
                                    deadline_at: first_deadline, job_id: 'job-old')

    action.plan(7, 'key', 'token')
  end

  def test_plan_keeps_the_ticket_identity_and_deadline_when_the_marker_belongs_to_another_job
    ticket_deadline = Time.now.to_i + 600
    marker_deadline = Time.now.to_i + 900
    ticket = { scvmm_id: SCVMM_ID, vm_id: SCVMM_ID, job_id: 'job-ticket', deadline_at: ticket_deadline }
    ride = stub
    ride.stubs(:claimed).returns(ticket)
    ride.stubs(:canonical_id).returns(SCVMM_ID)
    marker = { 'state' => 'pending', 'job_id' => 'job-marker', 'deadline_at' => marker_deadline }
    completion = stub(marker_snapshot: marker)
    resource = stub(scvmm_management?: true, bootdisk_ride: ride, scvmm_job_completion: completion)
    ::ComputeResource.stubs(:unscoped).returns(stub(find: resource))
    action = ForemanHyperv::BootdiskPull.allocate

    action.expects(:plan_self).with(cr_id: 7, ticket_key: 'key', claim_token: 'token',
                                    deadline_at: ticket_deadline, job_id: 'job-ticket')

    action.plan(7, 'key', 'token')
  end

  def test_the_poll_passes_the_planned_deadline_to_the_wait
    deadline = Time.now.to_i + 600
    action = ForemanHyperv::BootdiskPull.allocate
    action.stubs(:input).returns(ticket_key: 'key', claim_token: 'token', deadline_at: deadline,
                                 job_id: 'job-new')
    action.stubs(:external_task).returns({})
    resource = mock
    resource.expects(:bootdisk_wait_state).with do |key, token, state|
      key == 'key' && token == 'token' && state['deadline_at'] == deadline &&
        state['job_id'] == 'job-new'
    end.returns({ 'state' => 'waiting' })
    action.stubs(:compute_resource).returns(resource)

    action.invoke_external_task
  end

  def assert_claim_is_live_in(task_state)
    Rails.stubs(:cache).returns(TestSupport::FakeCacheStore.new)
    seed_ride(SCVMM_ID, task_id: 'task-1')
    ForemanTasks::Task.stubs(:find_by).with(id: 'task-1').returns(stub(state: task_state))
    resource = ForemanHyperv::Hyperv.new(name: 'scvmm-cr')
    resource.stubs(:id).returns(7)

    assert resource.bootdisk_ride.active?(SCVMM_ID), "a claim whose task is #{task_state}"
  end
end
