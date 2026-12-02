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
  end

  # ---- track / close_all ----

  def test_track_returns_the_client_it_tracked
    client = ClosableClient.new
    assert_same client, ForemanHyperv::ClientRegistry.track(client)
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

  def build_task(cr_id: 7, ticket_key: 'TK-9')
    # A run-phase double: the hash mirrors what plan_self puts in the real
    # input. These tests measure client-close semantics of run; the plan
    # shape is proven by the scheduler test in hyperv_bootdisk_iso_test —
    # calling plan here would need a live planning context (plan_self).
    task = ForemanHyperv::BootdiskPull.allocate
    task.instance_variable_set(:@input, { cr_id: cr_id, ticket_key: ticket_key })
    task.instance_variable_set(:@output, {})
    task
  end

  def test_the_pull_task_closes_tracked_clients_when_it_finishes
    task = build_task
    client = ClosableClient.new
    compute = Object.new
    compute.define_singleton_method(:bootdisk_finish_pull) do |_key|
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
    compute = Object.new
    compute.define_singleton_method(:bootdisk_finish_pull) do |_key|
      ForemanHyperv::ClientRegistry.track(client)
      raise ForemanHyperv::OperationRefused, 'the pull died mid-flight'
    end
    ::ComputeResource.stubs(:unscoped).returns(stub(find: compute))

    assert_raises(ForemanHyperv::OperationRefused) { task.run }

    assert_equal 1, client.close_count, 'a failed pull still ends its shells'
  end
end
