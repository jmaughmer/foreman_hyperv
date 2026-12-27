# frozen_string_literal: true

require 'test_helper'

# the role add rides the client that built the machine, at the identity
# the placement ladder resolved — never the endpoint client addressed by the
# model's post-merge name.
#
# The cross-node clustered create built the
# machine on NODE2 through its per-node client — VM, disks, and NIC all
# landed where the ladder pointed — and then add_cluster_role_proven dialled
# the ENDPOINT's fog client with computer_name: vm.computer_name. That name is
# not the address the ladder dialled: fog's create merges the host's New-VM
# answer back over the model with every return field, and ComputerName in that
# answer is the node's own name ("NODE2", the NetBIOS name). The
# endpoint client's WinRM guard admits only its endpoint and names already
# connected, so the bare node name was refused before the cmdlet ran — the Add
# never executed, the readback never found a role, and the strand contract left
# a machine on Volume1 for an operator. Every other node-routed operation in
# this plugin (the ladder, find_vm_by_uuid's fallback) dials the node's own
# client with the resolved ADDRESS; the role add was the one writer that
# re-derived an identity from the model instead of using the one already
# resolved.
class HypervRoleAddRoutingTest < ActiveSupport::TestCase
  HOST = 'node1'
  CR_URL = "http://#{HOST}:5985/wsman".freeze
  VOL1 = 'C:\ClusterStorage\Volume1'
  VM_NAME = 'routing-row'
  VM_ID = 'ab0cdba7-6c16-41a0-819c-352a9b08aeb0'
  NODE = 'NODE2'
  NODE_IP = '192.0.2.67'

  # One shared log so a test can see WHICH client received the add, not just
  # that some client did.
  class AddLog
    attr_reader :entries

    def initialize
      @entries = []
    end

    def record(service_tag, kwargs)
      @entries << { service: service_tag }.merge(kwargs)
    end
  end

  # The machine fog builds. It answers create the way the real fog does: the
  # host's reply merges back over the model, and ComputerName in that reply is
  # the node's own name — the identity the ladder dialled is gone from the
  # model the moment the machine exists. That overwrite is the whole trap this
  # suite pins.
  class RoutingVm
    # the plugin's fog extension gives every fog server this accessor;
    # a double of that class answers to it too.
    attr_accessor :switch_name_resolver, :computer_name, :path
    attr_reader :new_attributes, :id, :name

    def initialize(attributes, answer_name)
      @new_attributes = (attributes || {}).dup
      @answer_name = answer_name
      @computer_name = @new_attributes[:computer_name]
      @id = VM_ID
      @name = @new_attributes[:name]
    end

    def create(**_attrs)
      @computer_name = @answer_name
    end

    def placement_path=(value); end

    def generation
      :BIOS
    end

    def persisted?
      true
    end

    # The compound-era machine: the answer's rows plus the identity the create
    # asked for; the follow-ups only write onto it, and a rollback finds it
    # already persisted.
    def network_adapters
      @network_adapters ||= Struct.new(:rows) { def all(_opts = {}) = rows }.new([])
    end

    def teardown(**_kwargs); end

    def start; end
  end

  class RoutingServers
    def initialize(answer_name)
      @answer_name = answer_name
      @loaded = []
    end

    def new(attributes = nil)
      @built = RoutingVm.new(attributes, @answer_name)
    end

    # The compound's rehydrate: the answer's rows become the machine model.
    def load(rows)
      @loaded = Array(rows).map { |row| RoutingVm.new(row, @answer_name) }
    end

    attr_reader :built, :loaded
  end

  # A fog client double that records every role add it receives under its own
  # tag. Both the endpoint client and the per-node client are doubles of this
  # class, so "which client ran the Add" is an observable fact.
  class RoutingFog
    attr_reader :servers, :compound_calls

    def initialize(service_tag, log, answer_name)
      @service_tag = service_tag
      @log = log
      @servers = RoutingServers.new(answer_name)
      @compound_calls = []
    end

    # The compound create: one call composes the whole machine.
    def new_vm_compound(**attrs)
      @compound_calls << attrs
      { vm: { id: VM_ID, name: attrs[:name], state: 'Off' },
        network_adapters: [], hard_drives: [], role_added: false }
    end

    def add_cluster_virtual_machine_role(**kwargs)
      @log.record(@service_tag, kwargs)
      true
    end
  end

  def build_cr(answer_name: NODE)
    log = AddLog.new
    endpoint = RoutingFog.new(:endpoint, log, answer_name)
    node = RoutingFog.new(:node, log, answer_name)

    cr = ForemanHyperv::Hyperv.new(name: 'test-cr', url: CR_URL, user: 'u', password: 'p')
    cr.hyperv_node_overrides = "#{NODE.downcase} = #{NODE_IP}"
    cr.stubs(:client).returns(endpoint)
    cr.stubs(:client_for_node).with(NODE).returns(node)
    cr.stubs(:hypervisor).returns(stub('hypervisor', name: HOST, virtual_machine_path: 'C:\VMs',
                                                     virtual_hard_disk_path: 'C:\VMs\Disks'))
    cr.stubs(:validate_interfaces)
    cr.stubs(:validate_volumes)
    cr.stubs(:cluster_named).returns(stub('cluster', name: 'mock-cluster'))
    cr.stubs(:placement_storage).returns(
      ForemanHyperv::Hyperv::ApiStorageDomain.new('Cluster Volume1', VOL1, 100, 50, 50)
    )
    cr.stubs(:validate_placement!)
    cr.stubs(:clusterize?).returns(true)
    # The readback proof is own contract (pinned in the role-readback
    # suite, endpoint-based, unchanged here); the role is found on the first
    # pass so the ONLY variable in these two tests is where the Add was sent.
    cr.stubs(:readback_finds_role?).returns([true, nil])
    [cr, log]
  end

  def create_attrs(extra = {})
    { name: VM_NAME, cluster_name: 'mock-cluster', start: '0', generation: 2,
      memory_startup: '512', processor_count: '1',
      dynamic_memory_enabled: '0', notes: 'routing' }.merge(extra)
  end

  # ---- the node-rung: the Add rides the node client at the resolved address ----

  def test_a_node_routed_create_adds_the_role_on_the_node_client_at_its_address
    cr, log = build_cr
    cr.create_vm(create_attrs(computer_name: NODE))

    assert_equal 1, log.entries.size, 'the role Add is sent exactly once per create'
    add = log.entries.first
    assert_equal :node, add[:service],
                 'the Add runs where the machine was built — fog documents that the cluster ' \
                 'service being configured is the LOCAL one, and the endpoint client refuses ' \
                 'a bare node name its set has never dialed'
    assert_equal NODE_IP, add[:computer_name],
                 'the identity is the address the placement ladder resolved, not the name the ' \
                 'host merge wrote back over the model — the node answers its own NetBIOS name, ' \
                 'and the client that built the machine dials that address'
    assert_equal VM_ID, add[:id]
  end

  # ---- the self-rung: unchanged endpoint semantics, pinned against regression ----

  def test_a_self_rung_create_adds_the_role_on_the_endpoint_itself
    cr, log = build_cr(answer_name: HOST)
    cr.create_vm(create_attrs)

    assert_equal 1, log.entries.size
    add = log.entries.first
    assert_equal :endpoint, add[:service],
                 'a machine built through the resource own client keeps its role add on that ' \
                 'client: the endpoint is in its own set, and the ladder routed nothing away'
    assert_equal HOST, add[:computer_name],
                 'the self-rung identity stays the model name the endpoint itself answers'
  end

  def test_a_create_on_the_endpoint_ignores_an_override_that_names_it
    cr, log = build_cr(answer_name: HOST)
    cr.hyperv_node_overrides = "#{HOST} = 192.0.2.101:5995"
    cr.expects(:client_for_node).never

    cr.create_vm(create_attrs)

    assert_equal([[:endpoint, HOST]], log.entries.map { |entry| entry.values_at(:service, :computer_name) })
  end

  # ---- the standalone self rung: the URL's own host is the endpoint's identity ----

  # placement_target_names accepts URI(url).host beside the endpoint's own
  # name; a standalone create answering it used to fail self_rung_name?
  # (shortname only), enter the cluster address read — Get-Cluster on a host
  # that is not a cluster — and have the create refused.
  def test_a_standalone_create_on_the_url_host_name_stays_on_the_self_rung
    cr, = build_cr(answer_name: HOST)
    cr.stubs(:cluster_endpoint?).returns(false)
    cr.stubs(:hypervisor).returns(stub('hypervisor', name: 'HV1', virtual_machine_path: 'C:\VMs',
                                                     virtual_hard_disk_path: 'C:\VMs\Disks'))
    cr.stubs(:clusterize?).returns(false)
    cr.stubs(:cluster_named).returns(nil)
    cr.stubs(:placement_storage).returns(nil)
    cr.node_routing.expects(:discovered_address).never
    cr.expects(:client_for_node).never

    vm = cr.create_vm(create_attrs(cluster_name: nil, computer_name: HOST))

    assert_equal HOST, vm.computer_name
    assert_same cr.client.servers.loaded.first, vm, 'the machine is built through the endpoint itself'
  end

  # ---- ha_enabled: every spelling the API and hammer actually send ----------------

  # The old test was `attr[:ha_enabled].to_s != '0'`: a JSON body's real
  # `false` stringified to "false" and clustered the machine anyway — the
  # role was added, failback/owners applied, and destroy walked the clustered
  # path for an operator who had explicitly opted out.
  def test_ha_enabled_answers_every_spelling_the_api_and_hammer_send
    cr = ForemanHyperv::Hyperv.new(name: 'test-cr', url: CR_URL, user: 'u', password: 'p')

    [false, 'false', '0', 0].each do |off|
      refute cr.send(:clusterize?, ha_enabled: off), "#{off.inspect} must opt out"
    end
    [true, '1'].each do |on|
      assert cr.send(:clusterize?, ha_enabled: on), "#{on.inspect} stays clustered"
    end
    [nil, '', '   '].each do |blank|
      assert cr.send(:clusterize?, ha_enabled: blank), "#{blank.inspect} is no answer: blank means clustered"
    end
    assert cr.send(:clusterize?, {}), 'the create form never posts the flag: absent means clustered'
  end
end
