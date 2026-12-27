# frozen_string_literal: true

module ForemanHyperv
  # Reads several nodes at once. It never decides what a failed node means: the caller gets one
  # answer for each node, a value or an error, and turns the error into its own result.
  class NodeFanOut
    Answer = Struct.new(:node, :value, :error)

    # The cached answers come from this thread and only the rest go to the pool. The order is kept.
    # +cached+ answers nil for an item that must be read.
    def self.cache_first(items, cached:)
      answers = items.map(&cached)
      cold = answers.each_index.select { |index| answers[index].nil? }
      reads = BoundedFanOut.map(cold) { |index, _position| yield items[index] }
      cold.zip(reads) { |index, value| answers[index] = value }
      answers
    end

    def initialize(compute_resource)
      @resource = compute_resource
    end

    # Reads every named node except the endpoint's own. +prepare+ opens what the read needs, by
    # default the node's client. It runs on this thread, because only one thread may use a client
    # and the request closes them. The +endpoint+ read, when given, is the first answer, and its
    # failure raises.
    def read(names, endpoint: nil, prepare: ->(node) { @resource.client_for_node(node) })
      nodes = names.reject { |node| @resource.endpoint_serves_node?(node) }
      answers = nodes.map { |node| attempt(node) { prepare.call(node) } }
      ready = answers.reject(&:error)
      ready.unshift(Answer.new(nil, endpoint)) if endpoint

      reads = BoundedFanOut.map(ready) do |answer, _position|
        attempt(answer.node) { answer.node ? yield(answer.value) : endpoint.call }
      end
      raise reads.first.error if endpoint && reads.first.error

      by_node = reads.index_by(&:node)
      (endpoint ? [reads.first] : []) + answers.map { |answer| by_node.fetch(answer.node, answer) }
    end

    private

    def attempt(node)
      Answer.new(node, yield)
    rescue StandardError => e
      Answer.new(node, nil, e)
    end
  end
end
