# frozen_string_literal: true

require 'test_helper'

# A machine that is not clustered, on a node other than the endpoint's, and a
# cluster that does not answer: neither may look like a deleted machine.
class HypervNodeSearchTest < ActiveSupport::TestCase
  VM_GUID = '94f8b7b0-2a1d-4a1d-9f2e-6c0f1d2e3a4b'
  ADDRESSES = { 'NODE2' => '192.0.2.67', 'NODE3' => '192.0.2.68' }.freeze

  # The route cache is process-wide: a discovered route from one test would
  # answer the next test's lookup.
  setup { Rails.cache.clear }
  teardown { Rails.cache.clear }

  # A client whose machine read answers a machine, raises, or has no machine.
  class NodeClient
    attr_reader :reads

    def initialize(answer = nil)
      @answer = answer
      @reads = []
    end

    def servers
      self
    end

    def get(uuid, computer_name: nil)
      @reads << [uuid, computer_name]
      raise @answer if @answer.is_a?(Exception)

      @answer || raise(Fog::Errors::NotFound, 'No virtual machine is found')
    end
  end

  def build_cr(clustered: true, nodes: %w[NODE1 NODE2 NODE3], answers: {})
    cr = ForemanHyperv::Hyperv.new(name: 'test-cr', url: 'http://node1.example.com:5985/wsman',
                                   user: 'u', password: 'p')
    cr.stubs(:id).returns(7)
    cr.stubs(:client).returns(stub('endpoint', supports_clusters?: clustered))
    cr.stubs(:bootdisk_ride).returns(stub(active?: nil, abandon: nil, read_file: nil, machine_proxy: nil))
    cr.stubs(:find_vm_by_uuid_core).raises(Fog::Errors::NotFound, 'No virtual machine is found')
    cr.stubs(:vm_from_cluster_owner).returns(nil)
    cr.stubs(:cluster_node_names).returns(nodes)
    @clients = ADDRESSES.keys.index_with { |node| NodeClient.new(answers[node]) }
    ADDRESSES.each do |node, address|
      cr.node_routing.stubs(:discovered_address).with(node).returns(address)
      cr.stubs(:client_for_node).with(node).returns(@clients[node])
    end
    cr
  end

  test 'a machine that is not clustered is found on its own node and remembered' do
    vm = Object.new
    cr = build_cr(answers: { 'NODE3' => vm })

    assert_same vm, cr.find_vm_by_uuid(VM_GUID)
    assert_equal [[VM_GUID, '192.0.2.68']], @clients['NODE3'].reads
    assert_equal 'node3', cr.cluster_route_identity(VM_GUID)
  end

  test 'a change finds the same machine' do
    vm = Object.new

    assert_same vm, build_cr(answers: { 'NODE2' => vm }).find_vm_for_change(VM_GUID)
  end

  test 'a machine that no node has is deleted' do
    cr = build_cr

    assert_raises(ActiveRecord::RecordNotFound) { cr.find_vm_by_uuid(VM_GUID) }
    assert_equal true, cr.destroy_vm(VM_GUID)
    assert_equal 2, @clients['NODE2'].reads.size, 'each lookup asks a node once'
  end

  test 'a node that does not answer stops the delete and is named' do
    cr = build_cr(answers: { 'NODE2' => Errno::ECONNREFUSED.new })

    error = assert_raises(ForemanHyperv::OperationRefused) { cr.destroy_vm(VM_GUID) }
    assert_includes error.message, 'NODE2'
    refute_includes error.message, 'NODE3'
    assert_raises(ActiveRecord::RecordNotFound) { cr.find_vm_by_uuid(VM_GUID) }
  end

  test 'a node without a known address counts as no answer' do
    cr = build_cr
    cr.node_routing.stubs(:discovered_address).with('NODE3').raises(ForemanHyperv::OperationRefused, 'no address')

    error = assert_raises(ForemanHyperv::OperationRefused) { cr.destroy_vm(VM_GUID) }
    assert_includes error.message, 'NODE3'
  end

  test 'an endpoint that cannot say whether it is clustered stops the delete' do
    assert_raises(ForemanHyperv::OperationRefused) { build_cr(clustered: nil).destroy_vm(VM_GUID) }
    assert_raises(ForemanHyperv::OperationRefused) { build_cr(nodes: nil).destroy_vm(VM_GUID) }
  end

  test 'a stand-alone host asks no other node' do
    cr = build_cr(clustered: false)

    assert_equal true, cr.destroy_vm(VM_GUID)
    assert_empty @clients['NODE2'].reads
  end
end
