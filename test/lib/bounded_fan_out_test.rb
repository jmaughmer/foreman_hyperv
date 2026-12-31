# frozen_string_literal: true

require 'test_helper'
require 'timeout'

class BoundedFanOutTest < ActiveSupport::TestCase
  def test_answers_keep_the_order_of_the_items
    answers = ForemanHyperv::BoundedFanOut.map([3, 1, 2], limit: 2) { |item, index| [item * 10, index] }

    assert_equal [[30, 0], [10, 1], [20, 2]], answers
  end

  def test_no_items_run_nothing
    assert_empty ForemanHyperv::BoundedFanOut.map([], limit: 2) { flunk }
  end

  def test_an_error_the_block_does_not_rescue_reaches_the_caller_with_its_identity
    error = ArgumentError.new('boom')

    raised = assert_raises(ArgumentError) do
      ForemanHyperv::BoundedFanOut.map([2], limit: 1) { |item, _index| raise error if item == 2 }
    end

    assert_same error, raised
  end

  def test_the_first_failed_item_wins_and_the_others_still_run
    second_failed = Queue.new
    seen = Queue.new

    raised = assert_raises(ArgumentError) do
      ForemanHyperv::BoundedFanOut.map([1, 2, 3], limit: 2) do |item, _index|
        seen << item
        if item == 2
          second_failed << true
          raise 'the second item'
        end
        next item unless item == 1

        second_failed.pop
        raise ArgumentError, 'the first item'
      end
    end

    assert_equal 'the first item', raised.message
    assert_equal 3, seen.size
  end

  def test_a_worker_killed_while_it_raises_is_a_bounded_error
    error = assert_raises(RuntimeError) do
      Timeout.timeout(2) do
        ForemanHyperv::BoundedFanOut.map([1], limit: 1) do
          raise 'original'
        ensure
          Thread.current.kill
        end
      end
    end

    assert_match(/died/, error.message)
  end

  def test_an_interrupted_caller_leaves_no_worker_running
    worker = nil

    assert_raises(Timeout::Error) do
      Timeout.timeout(0.2) do
        ForemanHyperv::BoundedFanOut.map([1], limit: 1) do
          worker = Thread.current
          sleep
        end
      end
    end

    refute_predicate worker, :alive?
  end

  def test_the_worker_limit_is_bounded_and_every_source_runs_once
    active = 0
    maximum = 0
    seen = Queue.new
    mutex = Mutex.new
    items = (1..24).to_a

    answers = ForemanHyperv::BoundedFanOut.map(items, limit: 32) do |item, _index|
      mutex.synchronize do
        active += 1
        maximum = [maximum, active].max
      end
      sleep 0.01
      seen << item
      mutex.synchronize { active -= 1 }
      item
    end

    assert_equal items, answers
    assert_equal items.sort, seen.size.times.map { seen.pop(true) }.sort
    assert_operator maximum, :<=, 8
  end

  def test_a_worker_killed_before_an_answer_is_a_bounded_error
    error = assert_raises(RuntimeError) do
      Timeout.timeout(2) do
        ForemanHyperv::BoundedFanOut.map([1], limit: 1) { Thread.current.kill }
      end
    end

    assert_match(/died/, error.message)
  end

  def test_an_unrelated_thread_exception_is_never_captured_or_reraised
    unrelated_error = RuntimeError.new('unrelated request failed')
    worker_started = Queue.new
    release_worker = Queue.new
    unrelated = Thread.new do
      worker_started.pop
      begin
        raise unrelated_error
      rescue RuntimeError
        release_worker << true
      end
    end

    answers = nil
    raised = assert_raises(RuntimeError) do
      Timeout.timeout(2) do
        ForemanHyperv::BoundedFanOut.map([1], limit: 1) do
          worker_started << true
          release_worker.pop
          Thread.current.kill
        end
      end
    end

    assert_match(/died/, raised.message)
    assert_not_same unrelated_error, raised
    assert_equal [1], answers if answers
    unrelated.join
  ensure
    unrelated&.kill
    unrelated&.join
  end
end
