# frozen_string_literal: true

require 'test_helper'

class HypervNodeFanOutTest < ActiveSupport::TestCase
  Resource = Struct.new(:own_node, :prepared_on) do
    def endpoint_serves_node?(node)
      node == own_node
    end

    def client_for_node(node)
      prepared_on << Thread.current
      raise "no address for #{node}" if node == 'NODE4'

      node.downcase
    end
  end

  setup do
    @resource = Resource.new('NODE1', [])
    @fan_out = ForemanHyperv::NodeFanOut.new(@resource)
  end

  test 'each other node gets one answer, in order, whether it fails to open or to read' do
    answers = @fan_out.read(%w[NODE1 NODE2 NODE3 NODE4 NODE5]) do |client|
      sleep 0.05 if client == 'node2'
      raise 'no answer' if client == 'node3'

      "rows of #{client}"
    end

    assert_equal([['NODE2', 'rows of node2', nil], ['NODE3', nil, 'no answer'],
                  ['NODE4', nil, 'no address for NODE4'], ['NODE5', 'rows of node5', nil]],
                 answers.map { |answer| [answer.node, answer.value, answer.error&.message] })
    assert_equal [Thread.current], @resource.prepared_on.uniq, 'only the calling thread opens clients'
  end

  test 'the endpoint is the first answer and its failure raises' do
    answers = @fan_out.read(%w[NODE2], endpoint: -> { 'endpoint rows' }, &:upcase)
    assert_equal ['endpoint rows', 'NODE2'], answers.map(&:value)

    error = IOError.new('endpoint down')
    assert_same error, assert_raises(IOError) { @fan_out.read(%w[NODE2], endpoint: -> { raise error }, &:upcase) }
  end

  test 'cached items are answered here and only the rest are read' do
    read = Queue.new
    answers = ForemanHyperv::NodeFanOut.cache_first([1, 2, 3], cached: ->(item) { [] if item == 2 }) do |item|
      read << item
      item * 10
    end

    assert_equal [10, [], 30], answers
    assert_equal [1, 3], Array.new(read.size) { read.pop }.sort
  end
end
