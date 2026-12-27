# frozen_string_literal: true

module ForemanHyperv
  # Runs the block for each item on at most limit threads and returns answers
  # in input order. A worker exception reaches the caller unchanged; a worker
  # which dies before delivering an answer becomes a bounded error instead of
  # leaving a nil slot or a blocked consumer.
  module BoundedFanOut
    Answer = Struct.new(:value)
    WorkerState = Struct.new(:answers, :claimed, :mutex)
    UNSET = Object.new.freeze
    # The cap on WinRM shells one user may have open on a host sets this.
    MAX_WORKERS = 8
    WORKER_KEY = :foreman_hyperv_bounded_fan_out_worker

    # A native Queue is used when it accepts the work. The fallback always
    # contains every item, so failed pushes and pops cannot lose an item or
    # leave a worker waiting for a producer which will never arrive.
    class WorkQueue
      def initialize(items, queue:)
        @queue = queue
        @fallback = items.each_with_index.map { |item, index| [index, item] }
        @fallback_mutex = Mutex.new
        @fallback.each do |entry|
          @queue << entry
        rescue Exception # rubocop:disable Lint/RescueException
          break
        end
      end

      def pop
        entry = pop_native
        return entry if entry

        @fallback_mutex.synchronize { @fallback.shift }
      end

      def close
        @queue.close
      rescue Exception # rubocop:disable Lint/RescueException
        # Pops are non-blocking, so a failed close cannot strand a worker.
        nil
      end

      private

      def pop_native
        return nil if @queue.empty?

        @queue.pop(true)
      rescue Exception # rubocop:disable Lint/RescueException
        # A failed native pop is treated as drained; the fallback supplies the work.
        nil
      end
    end

    def self.map(items, limit: MAX_WORKERS, &block)
      raise ArgumentError, 'limit must be a positive Integer' unless limit.is_a?(Integer) && limit.positive?

      limit = [limit, MAX_WORKERS].min
      answers = Array.new(items.size, UNSET)
      claimed = Array.new(items.size, false)
      state = WorkerState.new(answers, claimed, Mutex.new)
      work = WorkQueue.new(items, queue: new_queue)
      workers = []
      errors = []
      observations = {}

      begin
        workers = spawn_workers(items, limit, work, state, observations, &block)
        join_workers(workers, errors)
      ensure
        cleanup(work, workers)
      end

      missing = answers.each_index.select { |index| answers[index].equal?(UNSET) }
      if missing.any?
        # A kill can interrupt exception unwinding before Thread#join reports
        # the exception. The raise observer retained the original object in
        # the shared channel before any answer was delivered.
        observed = observations[missing.first]
        errors.unshift(observed) if observed
        errors << RuntimeError.new("bounded fan-out worker died before item #{missing.first} answered") if errors.empty?
      end
      raise errors.first if errors.any?

      answers.map(&:value)
    end

    def self.spawn_workers(items, limit, work, state, observations, &block)
      Array.new([items.size, limit].min) do
        Thread.new do
          # join_workers is the terminal error channel; do not duplicate it as
          # an unobserved thread report for expected fallback doubles.
          Thread.current.report_on_exception = false
          Thread.current.thread_variable_set(WORKER_KEY, true)
          begin
            Rails.application.executor.wrap do
              until (entry = work.pop).nil?
                index, item = entry
                should_read = state.mutex.synchronize do
                  next false if state.claimed[index]

                  state.claimed[index] = true
                  true
                end
                next unless should_read

                value = observe_worker_call(block, item, index, state, observations)
                state.mutex.synchronize { state.answers[index] = Answer.new(value) }
              end
            end
          ensure
            Thread.current.thread_variable_set(WORKER_KEY, nil)
          end
        end
      end
    end

    # The raise observer runs only on its worker. A normal answer clears the
    # observation so a rescued exception cannot become a later worker's error.
    def self.observe_worker_call(block, item, index, state, observations)
      trace = TracePoint.new(:raise) do |event|
        Thread.handle_interrupt(Object => :never) do
          state.mutex.synchronize { observations[index] = event.raised_exception }
        end
      end
      trace.enable(target_thread: Thread.current)
      begin
        value = block.call(item, index)
        state.mutex.synchronize { observations.delete(index) }
        value
      ensure
        trace.disable
      end
    end

    def self.join_workers(workers, errors)
      workers.each do |worker|
        worker.join
      rescue Exception => e # rubocop:disable Lint/RescueException
        errors << e
      end
    end

    def self.cleanup(work, workers)
      work.close
      workers.each do |worker|
        worker.kill if worker.alive?
        worker.join
      rescue Exception # rubocop:disable Lint/RescueException
        nil
      end
    end

    def self.worker?
      Thread.current.thread_variable_get(WORKER_KEY) == true
    end

    def self.new_queue
      Queue.new
    end

    private_class_method :spawn_workers, :observe_worker_call, :join_workers, :cleanup, :new_queue
  end
end
