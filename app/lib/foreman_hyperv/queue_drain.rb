# frozen_string_literal: true

module ForemanHyperv
  # The one non-blocking queue pop every concurrent read pool rides. Every
  # source is queued before the first worker starts, so ThreadError means the
  # queue is drained for good — the caller stops rather than blocks a pooled
  # thread waiting on a push that will never come.
  module QueueDrain
    module_function

    # Pops without blocking, answering nil once the queue is drained.
    def pop(queue)
      queue.pop(true)
    rescue ThreadError
      nil
    end
  end
end
