# frozen_string_literal: true

module ForemanHyperv
  # Non-blocking queue pop used by the bounded read pool. A failed native
  # queue pop is treated as drained; BoundedFanOut's fallback work list then
  # supplies every source, so no worker waits on a broken producer.
  module QueueDrain
    module_function

    # Pops without blocking, answering nil once the queue is drained.
    def pop(queue)
      queue.pop(true)
    rescue Exception # rubocop:disable Lint/RescueException
      nil
    end
  end
end
