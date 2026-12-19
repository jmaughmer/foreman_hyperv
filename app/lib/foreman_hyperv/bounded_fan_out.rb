# frozen_string_literal: true

module ForemanHyperv
  # Runs the block for each item on a few threads and returns the answers in
  # the order of the items. An error the block does not rescue reaches the
  # caller when the threads are joined.
  module BoundedFanOut
    def self.map(items, limit:)
      answers = Array.new(items.size)
      queue = Queue.new
      items.each_with_index { |item, index| queue << [index, item] }
      workers = Array.new([items.size, limit].min) do
        Thread.new do
          Rails.application.executor.wrap do
            until (entry = QueueDrain.pop(queue)).nil?
              index, item = entry
              answers[index] = yield(item, index)
            end
          end
        end
      end
      workers.each(&:join)
      answers
    end
  end
end
