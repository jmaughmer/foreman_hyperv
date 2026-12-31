# frozen_string_literal: true

require 'test_helper'

# the query-side NIC match crosses nodes too — the endpoint's GUID is
# resolved to the shared switch name it names, exactly as the write side
# resolves it before fog dials the target.
#
# The acceptance shape, end to end: the machine was
# built on NODE2, NIC connected, disks on Volume1, the role Add landed — and
# core's own "Query instance details" step then died with "Could not find virtual
# machine network interface matching 192.0.2.161". setComputeDetails asks the
# created machine (select_nic) for the MAC of every physical Foreman NIC, and the
# match runs on mac (the Foreman NIC has none yet on create), then on switch
# identity. A virtual switch is a per-node resource: the NIC record carries the
# ENDPOINT's GUID for "External" (908ed04b-…), while the
# queried adapter answers the node's own GUID for the same switch
# (Get-VMNetworkAdapter on NODE2), under switch_name "External". Neither GUID
# matches the other off the endpoint node, the stored
# compute_attributes carry no switch_name, and the existing name fallback had
# nothing to compare — so the match fell through to nothing and the orchestration
# rolled the machine back. The endpoint's own switch listing is the one table
# that knows "this GUID IS that name", and the compute resource already reads it
# ; the created machine now carries that
# translation, and select_nic uses it as the last cross-node identity both sides
# can answer to.
class HypervSwitchNameMatchingTest < ActiveSupport::TestCase
  ENDPOINT_GUID = '908ed04b-1960-48b2-9cab-037e9cebf603' # NODE1's GUID for "External"
  NODE_GUID = '0f4f2b6d-2f77-4715-82a2-64881a921f57'     # NODE2's GUID, same "External"
  ADAPTER_ID = 'Microsoft:47BCF071-75B6-495B-A1C2-0A77622D482B\\84B39840-3455-4A56-A585-D84556520B89'

  # The Foreman NIC as core hands it to select_nic mid-orchestration: no MAC yet
  # (that is what the match must deliver), compute_attributes exactly as the form
  # stored them — the endpoint's GUID, an empty identity, nothing else.
  NicDouble = Struct.new(:mac, :compute_attributes, keyword_init: true)

  # One line of the endpoint's switch listing: the GUID the form value carries,
  # and the name every node of the cluster shares for it.
  Switch = Struct.new(:id, :name)

  def nic
    NicDouble.new(mac: nil, compute_attributes: { 'identity' => '', 'switch_id' => ENDPOINT_GUID,
                                                  'vlan_operation_mode' => 'Untagged' })
  end

  # An adapter exactly as the queried machine answers it: the node's
  # GUID, the shared name, a MAC already assigned by the hypervisor.
  AdapterDouble = Struct.new(:id, :mac, :name, :switch_id, :switch_name, :vlan_operation_mode, keyword_init: true)

  def adapter(attrs = {})
    AdapterDouble.new({ id: ADAPTER_ID, mac: '00:15:5d:01:42:10', name: 'Network Adapter',
                        switch_name: 'External', vlan_operation_mode: :Untagged }.merge(attrs))
  end

  def vm_model
    # The service answers the mode question the narrowing asks (the SCVMM
    # branch checks it first); this is the direct resource — the direct rung
    # rides, byte-unchanged.
    Fog::Hyperv::Compute::Server.new(service: stub('service', scvmm?: false))
  end

  # ---- the cross-node rung: the endpoint GUID names the shared switch ----

  def test_a_node_routed_adapter_matches_when_the_endpoint_guid_names_its_switch
    vm = vm_model
    vm.switch_name_resolver = ->(guid) { 'External' if guid.to_s.casecmp?(ENDPOINT_GUID) }
    n = nic

    matched = vm.select_nic([adapter(switch_id: NODE_GUID)], n)

    assert_not_nil matched,
                   'the adapter on NODE2 carries the node GUID for the very switch the NIC record ' \
                   'names by the ENDPOINT GUID; the endpoint listing already proves both GUIDs are ' \
                   'named "External", and matching may throw away a machine over the mismatch that ' \
                   'translation resolves'
    assert_equal ADAPTER_ID, matched.id
    assert_equal ADAPTER_ID, n.compute_attributes['identity'],
                 'the identity recorded on the NIC stays the adapter id — the edit path reads ' \
                 'the machine back through it and must not re-derive it from any GUID'
  end

  def test_an_adapter_without_a_switch_is_not_taken_for_a_named_switch
    loose = adapter(id: 'loose', switch_id: nil, switch_name: nil)
    wanted = adapter(switch_id: ENDPOINT_GUID)

    assert_equal ADAPTER_ID, vm_model.select_nic([loose, wanted], nic).id
  end

  def test_an_interface_without_a_switch_takes_the_adapter_without_one
    loose = adapter(id: 'loose', switch_id: nil, switch_name: nil)
    unplugged = NicDouble.new(mac: nil, compute_attributes: { 'switch_id' => '', 'vlan_operation_mode' => 'Untagged' })

    assert_equal 'loose', vm_model.select_nic([adapter(switch_id: ENDPOINT_GUID), loose], unplugged).id
  end

  def test_the_resolved_name_still_has_to_answer_the_adapter_s_switch
    vm = vm_model
    vm.switch_name_resolver = ->(_guid) { 'Mgmt' }

    assert_nil vm.select_nic([adapter(switch_id: NODE_GUID)], nic),
               'a switch the endpoint names differently is a different switch — the translation ' \
               'may bridge GUIDs, it may not invent connectivity'
  end

  # ---- the self rung: unchanged endpoint semantics, pinned ----

  def test_a_machine_on_the_endpoint_node_still_matches_on_the_guid_alone
    vm = vm_model
    n = nic

    matched = vm.select_nic([adapter(switch_id: ENDPOINT_GUID)], n)

    assert_not_nil matched, 'on the endpoint itself the stored GUID IS the adapter GUID — no resolver attached'
    assert_equal ADAPTER_ID, n.compute_attributes['identity']
  end

  def test_a_different_switch_still_does_not_match_without_any_translation
    assert_nil vm_model.select_nic([adapter(switch_id: NODE_GUID, switch_name: 'Mgmt')], nic),
               'no resolver, no name in the NIC attributes: a foreign GUID with a foreign name ' \
               'stays no match — the bridge exists only where the endpoint proves it'
  end

  # ---- the attach: create hands the translation to the machine core reads back ----

  # The the contract harness, kept whole: this test rides the same create_vm path to
  # prove the machine RETURNED TO CORE carries the endpoint translation.
  HOST = 'node1'
  CR_URL = "http://#{HOST}:5985/wsman".freeze
  VOL1 = 'C:\ClusterStorage\Volume1'
  VM_NAME = 'switch-row'
  VM_ID = '47bcf071-75b6-495b-a1c2-0a77622d482b'
  NODE = 'NODE2'
  NODE_IP = '192.0.2.67'

  class AttachVm
    attr_accessor :switch_name_resolver, :computer_name, :path
    attr_reader :new_attributes, :id, :name

    def initialize(attributes)
      @new_attributes = (attributes || {}).dup
      @computer_name = 'NODE2'
      @id = VM_ID
      @name = @new_attributes[:name]
    end

    # The compound-era machine: the answer's rows plus the identity the create
    # asked for; the follow-ups only write onto it.
    def network_adapters
      @network_adapters ||= Struct.new(:rows) { def all(_opts = {}) = rows }.new([])
    end

    def teardown(**_kwargs); end

    def persisted?
      true
    end
  end

  class AttachServers
    def new(attributes = nil)
      @built = AttachVm.new(attributes)
    end

    # The compound's rehydrate: the answer's rows become the machine model.
    def load(rows)
      Array(rows).map { |row| AttachVm.new(row) }
    end

    attr_reader :built
  end

  class AttachFog
    attr_reader :servers, :compound_calls

    def initialize
      @servers = AttachServers.new
      @compound_calls = []
    end

    # The compound create: one call composes the whole machine.
    def new_vm_compound(**attrs)
      @compound_calls << attrs
      { vm: { id: VM_ID, name: attrs[:name], state: 'Off' },
        network_adapters: [], hard_drives: [], role_added: false }
    end

    def add_cluster_virtual_machine_role(**_kwargs)
      true
    end
  end

  def build_cr
    cr = ForemanHyperv::Hyperv.new(name: 'test-cr', url: CR_URL, user: 'u', password: 'p')
    cr.hyperv_node_overrides = "#{NODE.downcase} = #{NODE_IP}"
    cr.stubs(:client).returns(AttachFog.new)
    cr.stubs(:client_for_node).with(NODE).returns(AttachFog.new)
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
    cr.stubs(:readback_finds_role?).returns([true, nil])
    # The endpoint's own switch listing — the one table that knows the GUID behind
    # the form value and the name every node shares.
    cr.stubs(:switches).returns([Switch.new(ENDPOINT_GUID, 'External')])
    cr
  end

  def test_a_created_machine_carries_the_endpoint_translation_of_its_switch_guids
    cr = build_cr
    vm = cr.create_vm(name: VM_NAME, cluster_name: 'mock-cluster', computer_name: NODE, start: '0',
                      generation: 2, memory_startup: '512', processor_count: '1',
                      dynamic_memory_enabled: '0', notes: 'switch')

    resolver = vm.switch_name_resolver
    assert_not_nil resolver,
                   'core reads the machine it was handed back to assign MACs (setComputeDetails -> ' \
                   'select_nic); the cross-node switch identity lives only on the endpoint listing, ' \
                   'so the machine core holds must carry that translation'
    assert_equal 'External', resolver.call(ENDPOINT_GUID),
                 'the endpoint GUID the form stored resolves to the name every node shares'
    assert_nil resolver.call('ffffffff-ffff-ffff-ffff-ffffffffffff'),
               'a GUID the endpoint listing does not answer stays unresolved — bridging only ' \
               'what the endpoint itself proves'
  end

  # ---- the bare API rung: a NIC that never stated Hyper-V intent ----

  # A host POSTed to /api/v2/hosts without interfaces_attributes gets a plain
  # NIC record: no compute attributes (only the form renders the switch and
  # VLAN fields) and no MAC — and the MAC is what the match must DELIVER, not
  # what it may require. The created machine answers exactly one adapter, so
  # the request's single NIC and that adapter are the same thing; the first
  # live API create died in core's setComputeDetails on exactly this match.

  def test_a_bare_api_nic_matches_the_machines_only_adapter
    vm = vm_model
    n = NicDouble.new(mac: nil, compute_attributes: {})

    matched = vm.select_nic([adapter], n)

    assert_not_nil matched,
                   'a NIC with no stated Hyper-V intent against a machine with one adapter: ' \
                   'there is nothing to verify and nothing to choose between'
    assert_equal ADAPTER_ID, n.compute_attributes['identity'],
                 'the match records the adapter identity like every other rung — the edit path ' \
                 'reads the machine back through it'
  end

  def test_a_bare_api_nic_refuses_to_choose_between_two_adapters
    # Real adapters always answer their switch GUID; the networking rung may
    # not rescue a bare NIC by comparing two unknowns either.
    first = adapter(switch_id: NODE_GUID)
    second = adapter(id: 'Microsoft:SECOND', mac: '00:15:5d:01:42:11', switch_id: NODE_GUID)

    assert_nil vm_model.select_nic([first, second], NicDouble.new(mac: nil, compute_attributes: {})),
               'two adapters and a NIC that never said which one is a guess the match will not make'
  end

  def test_a_mac_carrying_nic_still_matches_on_the_mac_before_any_bare_rung
    second = adapter(id: 'Microsoft:SECOND', mac: '00:15:5d:01:42:11')
    n = NicDouble.new(mac: '00:15:5d:01:42:11', compute_attributes: {})

    matched = vm_model.select_nic([adapter, second], n)

    assert_equal 'Microsoft:SECOND', matched&.id,
                 'a stored MAC (rebuild, edit) is stated intent and outranks positional matching'
  end

  def test_a_switch_only_nic_rides_the_untagged_default_it_created
    n = NicDouble.new(mac: nil, compute_attributes: { 'switch_id' => ENDPOINT_GUID })

    assert_not_nil vm_model.select_nic([adapter(switch_id: ENDPOINT_GUID)], n),
                   'an API NIC may state the switch and no VLAN mode — the create rode the ' \
                   'Untagged default and the adapter answers it; requiring a stated mode here ' \
                   'would kill the same create one rung later than the bare-NIC case'
  end

  def test_a_switch_only_nic_does_not_claim_an_adapter_wearing_a_vlan
    trunk = adapter(switch_id: ENDPOINT_GUID, vlan_operation_mode: :Trunk)

    assert_nil vm_model.select_nic([trunk],
                                   NicDouble.new(mac: nil, compute_attributes: { 'switch_id' => ENDPOINT_GUID })),
               'a NIC that never spoke VLAN does not take an adapter someone explicitly dressed ' \
               'for a trunk — silence means the default, not any adapter'
  end
end
