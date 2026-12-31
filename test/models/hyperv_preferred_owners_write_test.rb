# frozen_string_literal: true

require 'test_helper'
require 'fog/hyperv/compute/models/network_adapter_vlan'

# preferred owners get their WRITE surface. The write is real on the wire:
# Set-ClusterOwnerNode -Owners sticks; the clear is -Owners '' because @()
# and $null are refused. This suite pins the plugin's half:
#
#   1. the write gate is the capability constant AND the client method — a
#      write IS a request this side can probe for, unlike the read field;
#   2. the plugin never dials with a name the cluster may not have: node
#      names are membership-checked against the cluster's own node list, and
#      a failed membership read refuses rather than guessing (names arrive
#      canonical-cased from that list, so the cluster's stored value and the
#      form's option list stay the same strings);
#   3. the edit form applies the list ONLY on a clustered machine and ONLY on
#      change — a selection equal to the cluster's answer (same nodes, same
#      order; case being the one thing the cluster is known not to
#      preserve) must not spend a write, and a REORDERED list is a change,
#      because the order is the priority;
#   4. fog's refusals land as the plugin's refused error carrying the
#      cluster's own words; "not clustered" and "cluster said no" both refuse
#      an operator's save rather than half-succeed, and so does an owners edit
#      naming owners against a role read that cannot confirm one;
#   5. vm_compute_attributes carries the current list in the cluster's own
#      priority order — the form's option list rides the same order, so an
#      untouched save compares equal — and the form surface
#     (cluster_preferred_owners_for) answers nil whenever it cannot honestly
#      offer the control.
class HypervPreferredOwnersWriteTest < ActiveSupport::TestCase
  HOST = 'node1'
  CR_URL = "http://#{HOST}:5985/wsman".freeze
  VM_ID = 'e8f37f42-11c4-4a5e-9b3a-0f2d8c1a6b77'
  VM_NAME = 'ha-row.example.com'

  NodeDouble = Struct.new(:name, keyword_init: true)
  VmDouble = Struct.new(:id, :name, keyword_init: true)

  # A role exactly as the installed fog's model answers it, carrying the
  # the contract preferred_node_names field the write's change-detect reads.
  OwnersRoleDouble = Struct.new(:name, :virtual_machine_id, :owner_node, :auto_failback, :attributes,
                                keyword_init: true) do
    def auto_failback_type
      attributes[:auto_failback_type]
    end

    def preferred_node_names
      attributes[:preferred_node_names]
    end
  end

  class RolesDouble
    attr_reader :calls

    def initialize(roles)
      @roles = roles
      @calls = 0
    end

    # Like fog: a read that did not ask for owners answers none.
    def all(filters = nil)
      @calls += 1
      return @roles unless filters.is_a?(Hash) && filters[:include_owners] == false

      @roles.map do |role|
        role.dup.tap { |copy| copy.attributes = role.attributes.merge(preferred_node_names: nil) }
      end
    end
  end

  # A cluster-answering fog on the the contract gem: it carries the failback and
  # owner-READ contract (this is the same partner the read shipped with), the
  # node list the membership check asks, and the owner WRITE the whole PR is
  # about. The write records what it was given so "exactly once, canonical,
  # unrouted" is an observable fact, and write_error answers the way a
  # refusing cluster does — with fog's own error class.
  class OwnersFog
    attr_reader :writes, :nodes_calls

    def initialize(roles_collection, nodes: %w[node1 node2], nodes_error: nil, write_error: nil)
      @roles_collection = roles_collection
      @nodes = nodes
      @nodes_error = nodes_error
      @write_error = write_error
      @writes = []
      @nodes_calls = 0
    end

    def cluster_virtual_machine_roles
      @roles_collection
    end

    def supports_clusters?
      true
    end

    def set_cluster_virtual_machine_role_auto_failback(**_args)
      true
    end

    def cluster_nodes
      @nodes_calls += 1
      raise @nodes_error if @nodes_error

      @nodes.map { |name| NodeDouble.new(name: name) }
    end

    def set_cluster_virtual_machine_role_owner_nodes(**kwargs)
      @writes << kwargs
      raise @write_error if @write_error

      true
    end
  end

  def ha_vm
    VmDouble.new(id: VM_ID, name: VM_NAME)
  end

  def owners_role(preferred: [], id: VM_ID)
    OwnersRoleDouble.new(name: VM_NAME, virtual_machine_id: id, owner_node: 'NODE1', auto_failback: false,
                         attributes: { name: VM_NAME, owner_node: 'NODE1', priority: 2000,
                                       auto_failback_type: 1, failback_window_start: nil,
                                       failback_window_end: nil, preferred_node_names: preferred })
  end

  def build_cr(fog)
    cr = ForemanHyperv::Hyperv.new(name: 'test-cr', url: CR_URL, user: 'u', password: 'p')
    cr.stubs(:client).returns(fog)
    ForemanHyperv::Hyperv.any_instance.stubs(:flap_pause)
    cr
  end

  # ---- the public write path ------------------------------------------------------

  def test_the_write_membership_checks_names_and_canonicalises_them
    fog = OwnersFog.new(RolesDouble.new([]))
    cr = build_cr(fog)

    assert cr.set_cluster_vm_preferred_owners(ha_vm, ['NODE2'])

    assert_equal 1, fog.writes.size
    write = fog.writes.first
    assert_equal VM_ID, write[:id]
    assert_equal ['node2'], write[:owner_nodes],
                 'names arrive canonical-cased from the cluster\'s own list, so the stored value ' \
                 'and the read-back stay the strings the form offers — the cluster does not ' \
                 'preserve case'
    assert_nil write[:computer_name],
               'the owners are pure cluster state: any node\'s cluster service answers — ' \
               'the role read runs this same way every listing — routing on a node name would hit ' \
               'the contract trap the endpoint client refuses names its set never dialled'
  end

  def test_the_clear_needs_no_membership
    fog = OwnersFog.new(RolesDouble.new([]))
    cr = build_cr(fog)

    assert cr.set_cluster_vm_preferred_owners(ha_vm, [])

    assert_equal 1, fog.writes.size
    assert_equal [], fog.writes.first[:owner_nodes],
                 '[] is the explicit unrestricted state; the fog maps it to the one clear ' \
                 'spelling (-Owners \'\')'
    assert_equal 0, fog.nodes_calls, 'a list with no names cannot name a wrong node'
  end

  def test_a_name_the_cluster_does_not_have_is_refused_before_the_wire
    fog = OwnersFog.new(RolesDouble.new([]))
    cr = build_cr(fog)

    error = assert_raises(ForemanHyperv::OperationRefused) { cr.set_cluster_vm_preferred_owners(ha_vm, ['node9']) }

    assert_includes error.message, 'node9'
    assert_empty fog.writes, 'the plugin does not dial with a node the cluster may not have'
  end

  def test_a_membership_read_that_fails_refuses_rather_than_guesses
    fog = OwnersFog.new(RolesDouble.new([]), nodes_error: Timeout::Error)
    cr = build_cr(fog)

    assert_raises(ForemanHyperv::OperationRefused) { cr.set_cluster_vm_preferred_owners(ha_vm, ['node1']) }

    assert_empty fog.writes, 'unknown nodes are not permission to write'
  end

  def test_a_node_named_twice_is_refused_before_the_wire
    fog = OwnersFog.new(RolesDouble.new([]))
    cr = build_cr(fog)

    assert_raises(ForemanHyperv::OperationRefused) { cr.set_cluster_vm_preferred_owners(ha_vm, %w[node1 NODE1]) }

    assert_empty fog.writes
  end

  def test_a_refusing_cluster_raises_the_plugin_refusal_carrying_its_words
    fog = OwnersFog.new(RolesDouble.new([]),
                        write_error: Fog::Hyperv::Errors::RolePropertyWriteRefused.new(
                          'the cluster refused the preferred-owners setting (Server Update Failed)'
                        ))
    cr = build_cr(fog)

    error = assert_raises(ForemanHyperv::OperationRefused) { cr.set_cluster_vm_preferred_owners(ha_vm, ['node1']) }

    assert_includes error.message, 'Server Update Failed',
                    'the operator sees what the cluster actually said, not a paraphrase'
  end

  def test_a_machine_without_a_role_raises_the_plugin_refusal
    fog = OwnersFog.new(RolesDouble.new([]),
                        write_error: Fog::Hyperv::Errors::ClusterRoleNotFound.new(
                          'the machine has no clustered role, so there are no preferred owners to set'
                        ))
    cr = build_cr(fog)

    assert_raises(ForemanHyperv::OperationRefused) { cr.set_cluster_vm_preferred_owners(ha_vm, ['node1']) }
  end

  # ---- save_vm: only a clustered machine, only on change ---------------------------

  def edit_attr(preferred_owners)
    attrs = { name: VM_NAME, start: '1', memory_startup: '512', processor_count: '1',
              dynamic_memory_enabled: '0', notes: 'owners' }
    attrs[:preferred_owners] = preferred_owners unless preferred_owners.nil?
    attrs
  end

  def edit_cr(fog, roles: [owners_role])
    cr = build_cr(fog)
    vm = stub('vm',
              id: VM_ID, name: VM_NAME, computer_name: 'node2', generation: :BIOS,
              dynamic_memory_enabled: false, dirty?: false, attributes: {})
    vm.stubs(:processor_count=)
    vm.stubs(:notes=)
    vm.stubs(:memory_startup=)
    vm.stubs(:dynamic_memory_enabled=)
    cr.stubs(:find_vm_for_change).returns(vm)
    cr.stubs(:validate_placement!)
    cr.stubs(:update_interfaces)
    cr.stubs(:update_volumes)
    cr.stubs(:cluster_role_with_owners).returns(roles.first || :no_role)
    [cr, vm]
  end

  def test_a_changed_selection_on_a_clustered_machine_writes_once
    fog = OwnersFog.new(RolesDouble.new([]))
    cr, = edit_cr(fog, roles: [owners_role(preferred: [])])

    cr.save_vm(VM_ID, edit_attr(['node2']))

    assert_equal 1, fog.writes.size
    assert_equal ['node2'], fog.writes.first[:owner_nodes]
  end

  def test_a_selection_equal_to_the_cluster_answer_writes_nothing
    # Case is the one thing the cluster is known not to preserve; an
    # operator who touched nothing must not spend a write on it.
    fog = OwnersFog.new(RolesDouble.new([]))
    cr, = edit_cr(fog, roles: [owners_role(preferred: %w[node1 NODE2])])

    cr.save_vm(VM_ID, edit_attr(%w[NODE1 node2]))

    assert_empty fog.writes
  end

  def test_clearing_the_selection_writes_the_empty_list
    fog = OwnersFog.new(RolesDouble.new([]))
    cr, = edit_cr(fog, roles: [owners_role(preferred: ['node1'])])

    cr.save_vm(VM_ID, edit_attr(['']))

    assert_equal 1, fog.writes.size
    assert_empty fog.writes.first[:owner_nodes]
  end

  def test_a_form_without_the_control_changes_no_owners
    fog = OwnersFog.new(RolesDouble.new([]))
    cr, = edit_cr(fog)

    cr.save_vm(VM_ID, edit_attr(nil))

    assert_empty fog.writes, 'no key is not an empty list: the clear has to be submitted to be meant'
  end

  def test_a_stale_key_on_a_machine_without_a_role_is_neither_written_nor_fatal
    fog = OwnersFog.new(RolesDouble.new([]))
    cr, = edit_cr(fog, roles: [])

    cr.save_vm(VM_ID, edit_attr(['']))

    assert_empty fog.writes, 'the control renders only on a clustered machine; a stale attribute ' \
                             'with nothing to configure must not brick every later save'
  end

  def test_a_refused_owners_write_fails_the_save
    fog = OwnersFog.new(RolesDouble.new([]),
                        write_error: Fog::Hyperv::Errors::RolePropertyWriteRefused.new(
                          'the cluster refused the preferred-owners setting (Failed to retrieve the node)'
                        ))
    cr, = edit_cr(fog, roles: [owners_role(preferred: [])])

    assert_raises(ForemanHyperv::OperationRefused) { cr.save_vm(VM_ID, edit_attr(['node2'])) }
  end

  def test_a_reordered_selection_writes_the_new_priority
    # The list is an ORDERED priority: the same nodes in a different order is
    # a different answer, and the cluster must receive the reorder.
    fog = OwnersFog.new(RolesDouble.new([]))
    cr, = edit_cr(fog, roles: [owners_role(preferred: %w[node1 node2])])

    cr.save_vm(VM_ID, edit_attr(%w[node2 node1]))

    assert_equal 1, fog.writes.size
    assert_equal %w[node2 node1], fog.writes.first[:owner_nodes]
  end

  def test_an_owners_edit_on_a_machine_without_a_role_refuses
    fog = OwnersFog.new(RolesDouble.new([]))
    cr, = edit_cr(fog, roles: [])

    assert_raises(ForemanHyperv::OperationRefused) { cr.save_vm(VM_ID, edit_attr(%w[node2])) }

    assert_empty fog.writes, 'a stand-alone machine on a cluster host has no role to own'
  end

  def test_an_owners_edit_on_an_unreadable_role_refuses_instead_of_vanishing
    fog = OwnersFog.new(RolesDouble.new([]))
    cr, = edit_cr(fog, roles: [])
    cr.stubs(:cluster_role_with_owners).returns(nil)

    error = assert_raises(ForemanHyperv::OperationRefused) { cr.save_vm(VM_ID, edit_attr(%w[node2])) }

    assert_includes error.message, 'Preferred owners'
    assert_empty fog.writes
  end

  def test_an_owners_edit_on_a_confident_stand_alone_refuses
    fog = OwnersFog.new(RolesDouble.new([]))
    cr, = edit_cr(fog, roles: [])
    cr.stubs(:cluster_role_with_owners).returns(:not_a_cluster)

    assert_raises(ForemanHyperv::OperationRefused) { cr.save_vm(VM_ID, edit_attr(%w[node2])) }

    assert_empty fog.writes, 'a confident stand-alone endpoint has no role to own'
  end

  def test_an_empty_stale_owners_key_never_bricks_a_save_on_an_unreadable_index
    fog = OwnersFog.new(RolesDouble.new([]))
    cr, = edit_cr(fog, roles: [])
    cr.stubs(:cluster_role_with_owners).returns(nil)

    cr.save_vm(VM_ID, edit_attr(['']))

    assert_empty fog.writes, 'a submission that names no owners has nothing to drop'
  end

  # ---- the form surface -------------------------------------------------------------

  def test_the_edit_form_offers_the_current_list_in_the_cluster_priority_order
    fog = OwnersFog.new(RolesDouble.new([owners_role(preferred: %w[node2 node1])]))
    cr = build_cr(fog)

    assert_equal %w[node2 node1], cr.cluster_preferred_owners_for(ha_vm),
                 'the cluster\'s stored order IS the priority — the first entry fails over ' \
                 'first — and the form and the change-detect both compare against it'
  end

  def test_the_owner_choices_lead_with_the_current_priority_then_the_rest
    cr = build_cr(OwnersFog.new(RolesDouble.new([])))

    assert_equal %w[node2 node1 node3], cr.cluster_owner_choices(%w[node2 node1], %w[node1 node2 node3]),
                 'the owned nodes lead in their stored order; the remaining nodes follow as the ' \
                 'node list gives them, so an untouched save submits the stored order'
    assert_equal %w[node2 node1], cr.cluster_owner_choices(%w[NODE2 Node1], %w[node1 node2]),
                 'the match is case-insensitive and the options carry the node list\'s own casing'
    assert_equal %w[node1 node2], cr.cluster_owner_choices([], %w[node1 node2]),
                 'the unrestricted state offers the plain node list'
    assert_equal %w[node1 node2], cr.cluster_owner_choices(%w[ghost node1], %w[node1 node2]),
                 'a preferred node the cluster no longer has is not an option'
    assert_nil cr.cluster_owner_choices(%w[node1], nil),
               'a failed node list offers nothing'
  end

  def test_the_unset_list_still_offers_the_control
    # [] is the positive "any node" state — the control shows with
    # nothing selected so the operator CAN restrict.
    fog = OwnersFog.new(RolesDouble.new([owners_role(preferred: [])]))
    cr = build_cr(fog)

    assert_equal [], cr.cluster_preferred_owners_for(ha_vm)
  end

  def test_the_control_hides_when_the_owner_read_failed
    nil_read = build_cr(OwnersFog.new(RolesDouble.new([owners_role(preferred: nil)])))
    assert_nil nil_read.cluster_preferred_owners_for(ha_vm),
               'unknown current owners offer no honest selection'

    no_role = build_cr(OwnersFog.new(RolesDouble.new([])))
    assert_nil no_role.cluster_preferred_owners_for(ha_vm), 'no role, nothing to offer'
  end

  def test_the_node_choices_are_sorted_and_survive_a_failed_read
    cr = build_cr(OwnersFog.new(RolesDouble.new([])))
    assert_equal %w[node1 node2], cr.cluster_node_names

    broken = build_cr(OwnersFog.new(RolesDouble.new([]), nodes_error: Timeout::Error))
    assert_nil broken.cluster_node_names, 'a list that cannot be read offers nothing; the page does not die'
  end

  def test_a_stand_alone_endpoint_offers_no_owners_control
    fog = OwnersFog.new(RolesDouble.new([]))
    fog.stubs(:supports_clusters?).returns(false)
    cr = build_cr(fog)

    assert_nil cr.cluster_preferred_owners_for(ha_vm)
    assert_nil cr.vm_compute_attributes(server_vm)[:preferred_owners],
               'a stand-alone endpoint answers the control question with no role read at all'
    assert_equal 0, fog.cluster_virtual_machine_roles.calls,
                 'the gate answers stand-alone before any role index is built'
  end

  # ---- vm_compute_attributes: the key that drives core's change-detect -------------

  def server_vm
    # A machine as core hands it to vm_compute_attributes: the attributes
    # hash the form is sliced from, plus the readers core's volume/interface
    # joins make — and the path the registration fallback reads when the
    # cluster reports no role. A real fog Server cannot be built bare — its
    # hard_drives key builds a service-backed collection — so the shape is
    # stubbed, the way every other suite here stubs a listed machine.
    vm = stub('vm', id: VM_ID, name: VM_NAME, computer_name: 'node1', path: '',
                    attributes: { id: VM_ID, name: VM_NAME, computer_name: 'node1',
                                  generation: 2, dynamic_memory_enabled: false,
                                  memory_maximum: 1_073_741_824, memory_minimum: 536_870_912,
                                  memory_startup: 536_870_912, notes: 'owners', processor_count: 1 },
                    hard_drives: [], interfaces: [],
                    foreman_firmware_type: 'uefi', tpm_enabled: false)
    vm.stubs(:load_display_summary!)
    vm
  end

  # The unbatched TPM read's accepted cost, pinned per call: the attribute
  # builder reads the TPM seam exactly once — the read core's change-detect
  # needs and no batch covers. The wire cost (one security shell per cold
  # UEFI instance) is fog's own contract, recorded in the WAN budget table;
  # what the plugin controls is reading it once, and a future in-plugin
  # multiplication shows up here.
  def test_compute_attributes_read_the_tpm_seam_exactly_once_per_call
    fog = OwnersFog.new(RolesDouble.new([]))
    cr = build_cr(fog)
    vm = server_vm
    vm.expects(:tpm_enabled).once.returns(false)

    cr.vm_compute_attributes(vm)
  end

  # A real fog adapter with its VLAN row already hydrated — the shape the
  # display summary leaves behind — and NO service: a projection read that
  # ever slipped to the wire would raise here (nil service) instead of paying
  # a shell on the page.
  def hydrated_adapter(index, access_vlan)
    nic = Fog::Hyperv::Compute::NetworkAdapter.new(id: "nic-#{index}", switch_name: 'LAN')
    nic.vlan_setting = Fog::Hyperv::Compute::NetworkAdapterVlan.new(
      operation_mode: :Access, private_vlan_mode: :Unknown, access_vlan_id: access_vlan
    )
    nic
  end

  # The 1-RTT Edit Host doctrine, pinned per call: the projection's ONE
  # display-summary read hydrates the rows it compares against — the per-NIC
  # VLAN rows ride the hydrated associations and the TPM seam rides the same
  # answer — so direct Edit Host pays the summary shell and nothing else. The
  # summary seam is read exactly once (never per row or per section).
  def test_compute_attributes_hydrate_the_projection_rows_in_one_display_read
    fog = OwnersFog.new(RolesDouble.new([]))
    cr = build_cr(fog)
    vm = server_vm
    vm.stubs(:interfaces).returns([hydrated_adapter(1, 5), hydrated_adapter(2, 0), hydrated_adapter(3, 12)])
    vm.expects(:load_display_summary!).once
    vm.expects(:tpm_enabled).once.returns(false)

    attrs = cr.vm_compute_attributes(vm)

    rows = attrs[:interfaces_attributes].values
    assert_equal 3, rows.size, 'every adapter projects'
    assert_equal 5, rows[0][:compute_attributes][:access_vlan_id],
                 'the VLAN row the display summary hydrated answers the projection'
    assert_not_includes rows[1][:compute_attributes], :access_vlan_id,
                        'a zero access VLAN projects as no row, like the wire answer'
    assert_equal 12, rows[2][:compute_attributes][:access_vlan_id]
  end

  def test_compute_attributes_carry_the_current_list_for_change_detect
    fog = OwnersFog.new(RolesDouble.new([owners_role(preferred: %w[node2 node1])]))
    cr = build_cr(fog)

    attrs = cr.vm_compute_attributes(server_vm)

    assert_equal %w[node2 node1], attrs[:preferred_owners],
                 'core compares the fresh read against the submitted form to decide whether to ' \
                 'call save_vm at all; the list rides the cluster\'s priority order and the ' \
                 'form\'s option list rides the same order, so an untouched save compares equal ' \
                 'and a reorder compares different'
  end

  def test_compute_attributes_omit_the_key_when_the_control_could_not_be_offered
    fog = OwnersFog.new(RolesDouble.new([]))
    cr = build_cr(fog)

    assert_not_includes cr.vm_compute_attributes(server_vm).keys, :preferred_owners,
                        'no honest selection, no key: a missing key round-trips as "not submitted" ' \
                        'rather than as a clear'
  end

  # ---- the fog model rides the key, as it rides auto_failback -----------------------

  def test_the_fog_machine_answers_the_owners_accessor_nil_and_assignable
    # The rebuild path hands stored compute_attributes (which may carry the
    # key) straight into servers.new — the accessor is what keeps a
    # round-tripped key from exploding as UnknownAttribute, exactly as the
    # auto_failback accessor does for the create form.
    server = Fog::Hyperv::Compute::Server.new
    assert_nil server.preferred_owners

    assigned = Fog::Hyperv::Compute::Server.new(preferred_owners: ['node1'])
    assert_equal ['node1'], assigned.preferred_owners
  end
end
