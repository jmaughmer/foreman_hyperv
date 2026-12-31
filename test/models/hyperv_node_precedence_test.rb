# frozen_string_literal: true

require 'test_helper'

# Which address each caller uses for a node. It matters when an override names the node that the
# compute resource itself connects to: the operator wrote the override, so it wins.
class HypervNodePrecedenceTest < ActiveSupport::TestCase
  VM_ID = '94f8b7b0-2a1d-4a1d-9f2e-6c0f1d2e3a4b'
  ENDPOINT = 'node1.example.com'
  OVERRIDES = "node1 = 192.0.2.101:5995\nnode2 = 192.0.2.102:5995"
  INTERFACES = {
    'clusterName' => 'mock-cluster',
    'interfaces' => (1..3).map do |number|
      { 'node' => "node#{number}", 'adapter' => 'External', 'network' => 'Cluster Network 1',
        'address' => "192.0.2.#{number}", 'netRole' => 3 }
    end
  }.freeze

  setup { Rails.cache.clear }
  teardown { Rails.cache.clear }

  # Records the machine reads of one connection. The endpoint also answers the cluster's addresses.
  class Client
    attr_reader :label

    def initialize(label, reads, vm: nil)
      @label = label
      @reads = reads
      @vm = vm
    end

    def supports_clusters?
      true
    end

    def servers
      self
    end

    def get(_uuid, computer_name: nil)
      @reads << [label, computer_name]
      @vm || raise(Fog::Errors::NotFound, 'No virtual machine is found')
    end

    def run_cmd(*, **)
      Struct.new(:stdout).new(INTERFACES.to_json)
    end
  end

  def build_cr(vm: nil)
    @reads = []
    cr = ForemanHyperv::Hyperv.new(name: 'test-cr', url: "http://#{ENDPOINT}:5985/wsman", user: 'u', password: 'p')
    cr.hyperv_node_overrides = OVERRIDES
    cr.stubs(:id).returns(7)
    cr.stubs(:clusters).returns([stub(name: 'mock-cluster')])
    cr.stubs(:client).returns(Client.new('endpoint', @reads, vm: vm))
    cr
  end

  def read_from(node)
    cr = build_cr(vm: Object.new)
    clients = Hash.new { |all, name| all[name] = Client.new("client of #{name}", @reads, vm: Object.new) }
    cr.define_singleton_method(:client_for_node) { |name| clients[name] }
    cr.read_vm_on_node(VM_ID, node)
    @reads
  end

  test 'a machine read uses the override first, then the endpoint, then the cluster address' do
    assert_equal [['client of node1', '192.0.2.101']], read_from('NODE1')
    assert_equal [['client of node2', '192.0.2.102']], read_from('NODE2')
    assert_equal [['client of node3', '192.0.2.3']], read_from('NODE3')
  end

  test 'a machine read of the endpoint node without an override uses the endpoint' do
    cr = build_cr(vm: Object.new)
    cr.hyperv_node_overrides = nil
    cr.expects(:client_for_node).never

    cr.read_vm_on_node(VM_ID, 'NODE1')

    assert_equal [['endpoint', ENDPOINT]], @reads
  end

  test 'the console uses the override first, then the endpoint, then the cluster address' do
    hosts = %w[NODE1 NODE2 NODE3].map do |owner|
      cr = build_cr
      cr.expects(:client_for_node).never
      cr.stubs(:find_vm_by_uuid)
        .returns(stub(ready?: true, id: VM_ID, name: 'web1', computer_name: owner, clustered?: true))
      cr.console(VM_ID)[:host]
    end

    assert_equal ['192.0.2.101', '192.0.2.102', '192.0.2.3'], hosts
  end

  test 'the console of the endpoint node without an override uses the endpoint' do
    cr = build_cr
    cr.hyperv_node_overrides = nil
    cr.stubs(:find_vm_by_uuid)
      .returns(stub(ready?: true, id: VM_ID, name: 'web1', computer_name: 'NODE1', clustered?: true))

    assert_equal ENDPOINT, cr.console(VM_ID)[:host]
  end

  test 'the machine search leaves the endpoint node out, override or not' do
    cr = build_cr
    reads = @reads
    cr.stubs(:find_vm_by_uuid_core).raises(Fog::Errors::NotFound, 'No virtual machine is found')
    cr.stubs(:vm_from_cluster_owner).returns(nil)
    cr.stubs(:cluster_node_names).returns(%w[NODE1 NODE2 NODE3])
    cr.define_singleton_method(:client_for_node) { |name| Client.new("client of #{name}", reads) }

    assert_raises(ActiveRecord::RecordNotFound) { cr.find_vm_by_uuid(VM_ID) }
    assert_equal [['client of NODE2', '192.0.2.102'], ['client of NODE3', '192.0.2.3']], @reads.sort
  end

  test 'the client of a node connects to the override, with its port, before the cluster address' do
    cr = build_cr
    endpoints = []
    Fog::Compute.stubs(:new).with { |options| endpoints << options[:hyperv_endpoint] }.returns(stub('node client'))

    %w[NODE1 NODE2 NODE3].each { |node| cr.client_for_node(node) }

    assert_equal ['http://192.0.2.101:5995/wsman', 'http://192.0.2.102:5995/wsman', 'http://192.0.2.3:5985/wsman'],
                 endpoints
  end
end
