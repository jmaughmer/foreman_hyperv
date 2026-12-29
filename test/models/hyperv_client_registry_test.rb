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

# The per-request fog client lifecycle: every client a request dials is
# tracked in the isolated execution state and closed when that request's
# execution completes, so the WinRM shell pipeline under a client never
# outlives the request that composed it.
class HypervClientRegistryTest < ActiveSupport::TestCase
  alias assert_not refute

  class ClosableClient
    attr_reader :close_count

    def initialize(close_error: nil)
      @close_count = 0
      @close_error = close_error
    end

    def close
      @close_count += 1
      raise @close_error if @close_error

      nil
    end
  end

  # The emptiness is the contract: the registry must hold and evict this
  # client without ever sending it a message.
  # rubocop:disable-next Lint/EmptyClass
  class UnclosableClient; end

  # A fog client the pool can judge: the reuse gate the warm session asks,
  # and the close counter the pool's answers are measured with.
  class PooledClient
    attr_reader :close_count

    def initialize(reusable: true)
      @close_count = 0
      @reusable = reusable
    end

    def reusable?
      @reusable
    end

    def close
      @close_count += 1
    end
  end

  def setup
    unless FOREMAN_BOOT || (defined?(Rails) && Rails.application)
      skip 'Needs a booted Foreman (rake test:plugins): these cover registry semantics.'
    end
    begin
      require 'mocha/minitest'
    rescue LoadError
      skip 'mocha is not available outside the Foreman bundle.'
    end
    ForemanHyperv::ClientRegistry.close_all
  end

  def teardown
    ForemanHyperv::ClientRegistry.close_all
    ForemanHyperv::ClientPool.close_all
  end

  # The cancellable stand-in for the idle timer: the tests fire the timer's
  # own callback (ClientPool.expire_idle) when they need it to run.
  def fake_task
    task = Object.new
    task.define_singleton_method(:cancel) { nil }
    task
  end

  # The pool's world for one test: the setting pinned, the pool drained on
  # both sides so no entry outlives the test that made it.
  def with_keep_session(enabled)
    Setting.stubs(:[]).with(:hyperv_keep_session).returns(enabled)
    ForemanHyperv::ClientPool.close_all
    yield
  ensure
    ForemanHyperv::ClientPool.close_all
  end

  # ---- track / close_all ----

  def test_track_returns_the_client_it_tracked
    client = ClosableClient.new
    assert_same client, ForemanHyperv::ClientRegistry.track(client)
  end

  def test_untrack_transfers_one_client_to_the_callers_ensure
    owned = ClosableClient.new
    tracked = ClosableClient.new
    ForemanHyperv::ClientRegistry.track(owned)
    ForemanHyperv::ClientRegistry.track(tracked)

    assert_same owned, ForemanHyperv::ClientRegistry.untrack(owned)
    ForemanHyperv::ClientRegistry.close_all

    assert_equal 0, owned.close_count
    assert_equal 1, tracked.close_count
    owned.close
    assert_equal 1, owned.close_count
  end

  def test_close_all_closes_every_tracked_client_once_and_empties_the_registry
    first = ClosableClient.new
    second = ClosableClient.new
    ForemanHyperv::ClientRegistry.track(first)
    ForemanHyperv::ClientRegistry.track(second)

    ForemanHyperv::ClientRegistry.close_all

    assert_equal 1, first.close_count
    assert_equal 1, second.close_count

    ForemanHyperv::ClientRegistry.close_all
    assert_equal 1, first.close_count, 'a closed client must not be closed twice'
    assert_equal 1, second.close_count
  end

  def test_a_client_that_refuses_to_close_does_not_stop_the_others
    broken = ClosableClient.new(close_error: RuntimeError.new('shell refuses'))
    healthy = ClosableClient.new
    ForemanHyperv::ClientRegistry.track(broken)
    ForemanHyperv::ClientRegistry.track(healthy)

    assert_nothing_raised { ForemanHyperv::ClientRegistry.close_all }

    assert_equal 1, broken.close_count
    assert_equal 1, healthy.close_count, 'a teardown error must not strand the next client'
  end

  def test_a_client_without_a_close_is_skipped
    ForemanHyperv::ClientRegistry.track(UnclosableClient.new)
    assert_nothing_raised { ForemanHyperv::ClientRegistry.close_all }
  end

  def test_close_all_on_an_empty_registry_is_silent
    assert_nothing_raised { ForemanHyperv::ClientRegistry.close_all }
  end

  def test_the_registry_is_isolated_per_execution_context
    client = ClosableClient.new
    other_thread_closed = nil
    ForemanHyperv::ClientRegistry.track(client)

    Thread.new { other_thread_closed = ForemanHyperv::ClientRegistry.close_all }.join

    assert_equal 0, client.close_count, 'another thread must not close this thread clients'

    ForemanHyperv::ClientRegistry.close_all
    assert_equal 1, client.close_count
    assert_not_nil other_thread_closed
  end

  # ---- the boot-disk pull task closes what it dialed, on both paths ----

  def build_task(cr_id: 7, ticket_key: 'TK-9', claim_token: 'claim-9')
    # A run-phase double: the hash mirrors what plan_self puts in the real
    # input. These tests measure client-close semantics of run; the plan
    # shape is proven by the scheduler test in hyperv_bootdisk_iso_test —
    # calling plan here would need a live planning context (plan_self).
    task = ForemanHyperv::BootdiskPull.allocate
    task.instance_variable_set(:@input, { cr_id: cr_id, ticket_key: ticket_key, claim_token: claim_token })
    task.instance_variable_set(:@output, {})
    task
  end

  def test_the_pull_task_closes_tracked_clients_when_it_finishes
    task = build_task
    client = ClosableClient.new
    compute = stub(bootdisk_wait_state: { 'state' => 'ended' })
    compute.define_singleton_method(:bootdisk_finish_pull) do |_key, _token|
      ForemanHyperv::ClientRegistry.track(client)
      true
    end
    ::ComputeResource.stubs(:unscoped).returns(stub(find: compute))

    task.run

    assert_equal true, task.output[:transferred]
    assert_equal 1, client.close_count, 'the task runs outside a web request: its own completion closes its clients'
  end

  def test_the_pull_task_closes_tracked_clients_even_when_the_pull_raises
    task = build_task
    client = ClosableClient.new
    compute = stub(bootdisk_wait_state: { 'state' => 'ended' })
    compute.define_singleton_method(:bootdisk_finish_pull) do |_key, _token|
      ForemanHyperv::ClientRegistry.track(client)
      raise ForemanHyperv::OperationRefused, 'the pull died mid-flight'
    end
    ::ComputeResource.stubs(:unscoped).returns(stub(find: compute))

    assert_raises(ForemanHyperv::OperationRefused) { task.run }

    assert_equal 1, client.close_count, 'a failed pull still ends its shells'
  end

  # ---- the warm-session pool: one idle client per process, opt-in ---------------

  def test_the_pool_is_inert_while_the_setting_is_off
    with_keep_session(false) do
      client = PooledClient.new
      ForemanHyperv::ClientRegistry.track(client, pool_key: 'k1')
      ForemanHyperv::ClientRegistry.close_all

      assert_equal 1, client.close_count, 'the tracked client closes at request end — the pool takes nothing'

      built = false
      result = ForemanHyperv::ClientPool.checkout('k1') do
        built = true
        :fresh
      end
      assert built, 'a checkout with the pool off builds fresh'
      assert_equal :fresh, result
    end
  end

  def test_a_warm_client_is_checked_back_out_for_the_same_key
    with_keep_session(true) do
      Concurrent::ScheduledTask.stubs(:execute).returns(fake_task)
      client = PooledClient.new
      ForemanHyperv::ClientRegistry.track(client, pool_key: 'k1')
      ForemanHyperv::ClientRegistry.close_all

      again = ForemanHyperv::ClientPool.checkout('k1') { :fresh }

      assert_same client, again, 'the next request to the same endpoint reuses the warm session'
      assert_equal 0, client.close_count
    end
  end

  # Three requests, each with its own compute resource object, as in Foreman.
  def assert_one_client_serves_three_requests
    with_keep_session(true) do
      Concurrent::ScheduledTask.stubs(:execute).returns(fake_task)
      client = PooledClient.new
      Fog::Compute.expects(:new).once.returns(client)

      3.times do |request|
        cr = ForemanHyperv::Hyperv.new(name: 'cr', url: 'http://node1.example.com:5985/wsman', user: 'u', password: 'p')
        cr.stubs(:node_routing).returns(stub(resolve: stub(endpoint: 'http://node2.example.com:5985/wsman')))
        assert_same client, yield(cr), "request #{request}"
        ForemanHyperv::ClientRegistry.close_all

        assert_equal 0, client.close_count, "request #{request} hands the client back"
      end
      ForemanHyperv::ClientPool.close_all
      assert_equal 1, client.close_count, 'after the last request the client waits in the pool'
    end
  end

  def test_a_kept_session_returns_to_the_pool_after_every_request
    assert_one_client_serves_three_requests(&:client)
  end

  def test_a_kept_session_of_a_node_returns_to_the_pool_after_every_request
    assert_one_client_serves_three_requests { |cr| cr.client_for_node('node2') }
  end

  def test_a_client_that_refuses_reuse_closes_at_checkin
    with_keep_session(true) do
      Concurrent::ScheduledTask.stubs(:execute).returns(fake_task)
      client = PooledClient.new(reusable: false)
      ForemanHyperv::ClientRegistry.track(client, pool_key: 'k1')
      ForemanHyperv::ClientRegistry.close_all

      assert_equal 1, client.close_count, 'a tainted client never waits idle'

      built = false
      ForemanHyperv::ClientPool.checkout('k1') do
        built = true
        :fresh
      end
      assert built, 'and the next request builds fresh'
    end
  end

  def test_the_idle_cap_evicts_the_oldest_entry
    with_keep_session(true) do
      Concurrent::ScheduledTask.stubs(:execute).returns(fake_task)
      first = PooledClient.new
      second = PooledClient.new
      ForemanHyperv::ClientRegistry.track(first, pool_key: 'k1')
      ForemanHyperv::ClientRegistry.close_all
      ForemanHyperv::ClientRegistry.track(second, pool_key: 'k2')
      ForemanHyperv::ClientRegistry.close_all

      assert_equal 1, first.close_count,
                   'the cap is one idle client per process: the newest check-in evicts the oldest'
      assert_equal 0, second.close_count
      assert_same second, ForemanHyperv::ClientPool.checkout('k2') { :fresh }
    end
  end

  def test_a_forked_process_drops_the_pool_without_closing_the_parent_s_sockets
    with_keep_session(true) do
      Concurrent::ScheduledTask.stubs(:execute).returns(fake_task)
      parent_client = PooledClient.new
      ForemanHyperv::ClientRegistry.track(parent_client, pool_key: 'k1')
      ForemanHyperv::ClientRegistry.close_all

      real_pid = Process.pid
      Process.stubs(:pid).returns(real_pid + 1)
      built = false
      result = ForemanHyperv::ClientPool.checkout('k1') do
        built = true
        :fresh
      end

      assert_equal 0, parent_client.close_count, "the child never closes the parent's duped sockets"
      assert built
      assert_equal :fresh, result
    ensure
      Process.unstub(:pid)
    end
  end

  def test_the_idle_timer_closes_a_still_idle_client
    with_keep_session(true) do
      Concurrent::ScheduledTask.stubs(:execute).returns(fake_task)
      client = PooledClient.new
      ForemanHyperv::ClientRegistry.track(client, pool_key: 'k1')
      ForemanHyperv::ClientRegistry.close_all

      ForemanHyperv::ClientPool.expire_idle(client)

      assert_equal 1, client.close_count, 'the idle timer closes what is still idle'
      built = false
      ForemanHyperv::ClientPool.checkout('k1') do
        built = true
        :fresh
      end
      assert built, 'and the expired entry answers the next request with a fresh build'
    end
  end

  def test_the_idle_timer_never_closes_a_checked_out_client
    with_keep_session(true) do
      Concurrent::ScheduledTask.stubs(:execute).returns(fake_task)
      client = PooledClient.new
      ForemanHyperv::ClientRegistry.track(client, pool_key: 'k1')
      ForemanHyperv::ClientRegistry.close_all
      warm = ForemanHyperv::ClientPool.checkout('k1') { :fresh }

      ForemanHyperv::ClientPool.expire_idle(warm)

      assert_same client, warm
      assert_equal 0, client.close_count, "the identity check: a stale timer never closes a live request's client"
    end
  end

  def test_reuse_never_resets_the_age_of_a_client
    with_keep_session(true) do
      Concurrent::ScheduledTask.stubs(:execute).returns(fake_task)
      client = PooledClient.new
      ForemanHyperv::ClientPool.birth_of(client)

      travel(5.minutes) do
        ForemanHyperv::ClientRegistry.track(client, pool_key: 'k1')
        ForemanHyperv::ClientRegistry.close_all
        assert_same client, ForemanHyperv::ClientPool.checkout('k1') { :fresh }
      end
      travel(11.minutes) do
        ForemanHyperv::ClientRegistry.track(client, pool_key: 'k1')
        ForemanHyperv::ClientRegistry.close_all
        assert_equal 1, client.close_count, 'a busy session still ends at MAX_AGE'
      end
    end
  end

  def test_a_client_born_too_old_never_waits_idle
    with_keep_session(true) do
      Concurrent::ScheduledTask.stubs(:execute).returns(fake_task)
      client = PooledClient.new
      old = Time.now.utc.to_f - (ForemanHyperv::ClientPool::MAX_AGE.to_i + 1)

      ForemanHyperv::ClientPool.checkin('k1', client, born_at: old)

      assert_equal 1, client.close_count, 'the age ceiling closes a stale candidate at check-in'
    end
  end
end
