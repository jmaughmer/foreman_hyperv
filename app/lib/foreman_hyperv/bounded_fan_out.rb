# frozen_string_literal: true

module ForemanHyperv
  # Runs the block for each item on a few threads and returns the answers in the order of the items.
  # When several items fail, the error of the first one in that order is raised.
  module BoundedFanOut
    Answer = Struct.new(:value, :error)
    # The cap on WinRM shells one user may have open on a host sets this.
    MAX_WORKERS = 8
    WORKER_KEY = :foreman_hyperv_bounded_fan_out_worker

    def self.map(items, limit: MAX_WORKERS, &block)
      raise ArgumentError, 'limit must be a positive Integer' unless limit.is_a?(Integer) && limit.positive?

      work = Queue.new
      items.each_with_index { |item, index| work << [item, index] }
      work.close
      answers = Array.new(items.size)
      run_workers([items.size, limit, MAX_WORKERS].min, work, answers, &block)

      failed = answers.find { |answer| answer&.error }
      raise failed.error if failed

      missing = answers.index(nil)
      raise "bounded fan-out worker died before item #{missing} answered" if missing

      answers.map(&:value)
    end

    def self.worker?
      Thread.current.thread_variable_get(WORKER_KEY) == true
    end

    def self.run_workers(count, work, answers, &block)
      workers = []
      count.times { workers << Thread.new { work_through(work, answers, &block) } }
      workers.each(&:join)
    ensure
      stop(workers)
    end

    # Only an interrupted caller or a serious error leaves workers behind.
    def self.stop(workers)
      workers.select(&:alive?).each do |worker|
        worker.kill
        worker.join
      rescue Exception # rubocop:disable Lint/RescueException
        nil # the caller's own error is raised
      end
    end

    def self.work_through(work, answers)
      Thread.current.report_on_exception = false # join raises it in the caller
      Thread.current.thread_variable_set(WORKER_KEY, true)
      Rails.application.executor.wrap do
        while (item, index = work.pop)
          answers[index] = begin
            Answer.new(yield(item, index))
          rescue StandardError => e
            Answer.new(nil, e)
          end
        end
      end
    end

    private_class_method :run_workers, :stop, :work_through
  end
end
