# frozen_string_literal: true

module ForemanHyperv
  # The bounded pool behind every background read. A full pool refuses new
  # work and releases its lock, so threads never grow without limit. The lock
  # keeps one refresh per key in flight. The executor wrap closes the worker's
  # clients (ClientRegistry.close_all), so no shell leaks.
  module BackgroundRead
    LOCK_PREFIX = 'foreman_hyperv/background-read'

    @synchronous = false
    @pool_mutex = Mutex.new

    class << self
      # The test toggle: synchronous runs the work inline, deterministically —
      # no sleeping, no thread flakes, no pool state.
      attr_accessor :synchronous

      def pool
        @pool_mutex.synchronize do
          @pool ||= Concurrent::ThreadPoolExecutor.new(
            min_threads: 1, max_threads: 4, max_queue: 16, fallback_policy: :abort
          )
        end
      end

      # One coalesced refresh: the lock answers false to a second caller while
      # the first is in flight. The block receives the found resource.
      def start(lock_key, compute_resource_id, lock_for: 60.seconds, &block)
        return false unless Rails.cache.write(lock_key, 1, unless_exist: true, expires_in: lock_for)

        work = lambda do
          Rails.application.executor.wrap { block.call(::ComputeResource.unscoped.find(compute_resource_id)) }
        rescue StandardError => e
          Rails.logger.warn("Background Hyper-V read failed: #{e.class}: " \
                            "#{ForemanHyperv::Text.sanitize(e.message)}")
        ensure
          Rails.cache.delete(lock_key)
        end
        synchronous ? work.call : pool.post(&work)
        true
      rescue Concurrent::RejectedExecutionError
        Rails.cache.delete(lock_key)
        Rails.logger.warn('Background Hyper-V read skipped: the queue is full')
        false
      end
    end

    at_exit { @pool&.shutdown }
  end
end
