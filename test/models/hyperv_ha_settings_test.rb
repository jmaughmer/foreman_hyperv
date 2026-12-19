# frozen_string_literal: true

require 'test_helper'

# what the cluster will DO about a machine becomes visible in the
# VM detail page — failover priority, automatic failback, and the failback
# window — read from the role object the page ALREADY pays to fetch, at no
# additional cluster cost.
#
# Why this is display-only: the three knobs are group properties this fog
# fork already reads on every role listing (grounded against a live
# cluster: a node answers PRIORITY, AutoFailbackType and the quorum-window
# group properties in their shipped defaults), and their WRITE is a separate, unmade
# contract. A knob an operator can read but must change in Failover Cluster
# Manager is honest; a half-editable knob is a trap.
#
# What this suite pins:
#   1. the documented cluster shape renders the labeled rows —
#      priority 2000 → "Medium (2000)", failback 1 → "On (1)", the
#      4294967295 sentinel → "None" (the documented map rides WITH its raw
#      value, because the raw value is what the cluster actually said);
#   2. values the map does not know show raw only (4500 is a priority, not
#      a guess), except failback, where fog's own rule is nonzero-is-on;
#   3. a cluster that answered nothing answers Unknown — never a word;
#   4. a fog without the failback contract says NOTHING about failback
#      (the the contract silence rule), while still showing priority, which
#      predates that contract;
#   5. a machine the cluster does not own, a cluster that could not answer,
#      and a machine with no id get NO section at all — the Registration
#      column already owns those answers;
#   6. the rows cost the page EXACTLY ONE role read, shared with the
#      Registration column's join.
#
# the contract adds the fourth row the same listing already carries: the cluster's
# preferred owners for this role. The three arrived states are three
# different claims — a list of node names is a
# restricted preference, [] is the cluster's own positive "no restricted list,
# any node may own" answer, and nil means the group's owner read FAILED, which
# must never render as "no restriction". A fog without the owner-node contract
# says NOTHING about owners: the the contract silence rule again, because "any node"
# would be a claim the read never made.
class HypervHaSettingsTest < ActiveSupport::TestCase
  HOST = 'node1'
  CR_URL = "http://#{HOST}:5985/wsman".freeze
  HA_VM = 'e8f37f42-11c4-4a5e-9b3a-0f2d8c1a6b77'
  OTHER = '3323c48a-a1bb-4609-b25d-b02013bc701f'
  SENTINEL = 4_294_967_295

  # A role as the installed fog's ClusterVirtualMachineRole answers it: the
  # attributes hash carrying the HA knobs verbatim, plus the derived readers
  # fog's own role model publishes alongside it.
  HaRoleDouble = Struct.new(:name, :virtual_machine_id, :owner_node, :attributes, keyword_init: true) do
    def auto_failback_type
      attributes[:auto_failback_type]
    end

    def preferred_node_names
      attributes[:preferred_node_names]
    end

    # The same derivation fog's own role model publishes: the raw type, or
    # nil when the cluster never reported it — never a silent false.
    def auto_failback
      type = attributes[:auto_failback_type]
      type.nil? ? nil : !type.to_i.zero?
    end
  end

  class RolesDouble
    attr_reader :calls, :filters

    def initialize(roles)
      @roles = roles
      @calls = 0
      @filters = []
    end

    # Like fog: a read that did not ask for owners answers none.
    def all(filters = nil)
      @calls += 1
      @filters << filters
      return @roles unless filters.is_a?(Hash) && filters[:include_owners] == false

      @roles.map do |role|
        role.dup.tap { |copy| copy.attributes = role.attributes.merge(preferred_node_names: nil) }
      end
    end
  end

  # The cluster-answering fog. The contract fog additionally answers the
  # failback WRITE method.
  class FogDouble
    def initialize(roles_collection)
      @roles_collection = roles_collection
    end

    def cluster_virtual_machine_roles
      @roles_collection
    end

    def supports_clusters?
      true
    end
  end

  class ContractFogDouble < FogDouble
    def set_cluster_virtual_machine_role_auto_failback(**_args)
      true
    end
  end

  # A cluster-capable fog on a stand-alone endpoint.
  class NonClusterFogDouble < FogDouble
    def supports_clusters?
      false
    end
  end

  # A roles read that raises: "could not answer", the plugin's nil index.
  class RaisingRolesDouble
    def all(_filters = nil)
      raise Timeout::Error
    end
  end

  VmDouble = Struct.new(:id, :name, :path, keyword_init: true)

  setup do
    # The stand-alone confirmation probe really sleeps between attempts
    # ; this suite pins the calls, never the clock.
    ForemanHyperv::Hyperv.any_instance.stubs(:flap_pause)
  end

  def ha_vm
    VmDouble.new(id: HA_VM, name: 'ha-row.example.com', path: 'http://hyperv/scim/v2/Machines/ha-row')
  end

  # The default preferred: [] is the state the cluster answers for every
  # group whose list is unset, so the pre-existing rows keep
  # facing exactly what the page faces.
  def ha_role(priority:, auto_failback_type:, window_start:, window_end:, id: HA_VM, preferred: [])
    HaRoleDouble.new(name: 'ha-row.example.com', virtual_machine_id: id, owner_node: 'NODE1',
                     attributes: { name: 'ha-row.example.com', owner_node: 'NODE1',
                                   priority: priority, auto_failback_type: auto_failback_type,
                                   failback_window_start: window_start, failback_window_end: window_end,
                                   preferred_node_names: preferred })
  end

  def build_cr(fog)
    cr = ForemanHyperv::Hyperv.new(name: 'test-cr', url: CR_URL, user: 'u', password: 'p')
    cr.stubs(:client).returns(fog)
    cr
  end

  def test_the_cluster_shape_renders_the_three_labeled_rows
    # The documented row shape: priority 2000, AutoFailbackType 1, no window.
    role = ha_role(priority: 2_000, auto_failback_type: 1, window_start: SENTINEL, window_end: SENTINEL)
    cr = build_cr(ContractFogDouble.new(RolesDouble.new([role])))

    ha = cr.cluster_ha_settings(ha_vm)

    assert_predicate ha, :found?, 'the cluster owns this machine, so the page may speak of its HA settings'
    assert_equal 'Medium (2000)', ha.priority_label,
                 'the documented word AND the raw number the cluster reported — the operator reads both'
    assert_equal 'On (1)', ha.auto_failback_label
    assert_equal 'None', ha.failback_window_label,
                 'the 4294967295 sentinel means no window, not minute 4294967295'
    assert_equal 'Any node (no restriction)', ha.preferred_owners_label,
                 'the [] an unset group answers is the cluster\'s own "no restricted list" state'
  end

  def test_the_rest_of_the_documented_map_renders_with_its_raw_alongside
    role = ha_role(priority: 3_000, auto_failback_type: 0, window_start: 120, window_end: 180)
    cr = build_cr(ContractFogDouble.new(RolesDouble.new([role])))

    ha = cr.cluster_ha_settings(ha_vm)

    assert_equal 'High (3000)', ha.priority_label
    assert_equal 'Off (0)', ha.auto_failback_label
    assert_equal '120–180 (raw cluster values)', ha.failback_window_label,
                 'a real window renders raw: the documented contract names the sentinel, not the unit'
  end

  def test_low_and_none_priorities_are_documented_words_not_mystery_numbers
    low = build_cr(ContractFogDouble.new(RolesDouble.new([ha_role(priority: 1_000, auto_failback_type: 2,
                                                                  window_start: SENTINEL, window_end: SENTINEL)])))
    none = build_cr(ContractFogDouble.new(RolesDouble.new([ha_role(priority: 0, auto_failback_type: 1,
                                                                   window_start: SENTINEL, window_end: SENTINEL)])))

    assert_equal 'Low (1000)', low.cluster_ha_settings(ha_vm).priority_label
    assert_equal 'None (0)', none.cluster_ha_settings(ha_vm).priority_label
    assert_equal 'On, in failback window (2)', low.cluster_ha_settings(ha_vm).auto_failback_label
  end

  def test_values_the_map_does_not_know_show_their_raw_never_a_guess
    role = ha_role(priority: 4_500, auto_failback_type: 7, window_start: SENTINEL, window_end: SENTINEL)
    cr = build_cr(ContractFogDouble.new(RolesDouble.new([role])))

    ha = cr.cluster_ha_settings(ha_vm)

    assert_equal '4500', ha.priority_label, 'an unmapped priority is a number, not a mapped word'
    assert_equal 'On (7)', ha.auto_failback_label, 'fog\'s own rule for the failback type is nonzero-is-on'
  end

  def test_a_cluster_that_answered_nothing_answers_unknown_not_a_word
    role = ha_role(priority: nil, auto_failback_type: nil, window_start: nil, window_end: nil, preferred: nil)
    cr = build_cr(ContractFogDouble.new(RolesDouble.new([role])))

    ha = cr.cluster_ha_settings(ha_vm)

    assert_predicate ha, :found?
    assert_equal 'Unknown', ha.priority_label
    assert_equal 'Unknown', ha.auto_failback_label
    assert_equal 'Unknown', ha.failback_window_label,
                 'missing attributes are not the sentinel: an unread window is not "no window"'
    assert_equal 'Unknown', ha.preferred_owners_label,
                 'a failed owner read is not the unset []: the two answers stay apart'
  end

  # -- the preferred-owners row ---------------------------------------

  # The restricted shape: the cluster keeps this machine on the named nodes
  # when it can. The row is the names exactly as the cluster answered them —
  # there is no documented word to ride beside them, the names ARE the value.
  def test_a_restricted_owner_list_shows_the_node_names_the_cluster_named
    role = ha_role(priority: 2_000, auto_failback_type: 1, window_start: SENTINEL, window_end: SENTINEL,
                   preferred: %w[node1 node3])
    cr = build_cr(ContractFogDouble.new(RolesDouble.new([role])))

    ha = cr.cluster_ha_settings(ha_vm)

    assert_equal 'node1, node3', ha.preferred_owners_label
  end

  # A one-node preference is the shape Set-ClusterOwnerNode -Owners node1
  # leaves behind — the row must read it without padding.
  def test_a_single_preferred_node_shows_alone
    role = ha_role(priority: 2_000, auto_failback_type: 1, window_start: SENTINEL, window_end: SENTINEL,
                   preferred: ['node2'])
    cr = build_cr(ContractFogDouble.new(RolesDouble.new([role])))

    assert_equal 'node2', cr.cluster_ha_settings(ha_vm).preferred_owners_label
  end

  # The owners row rides the listing the page already pays for: the role read
  # now carries Get-ClusterOwnerNode answers per group inside its ONE shell,
  # so a fourth HA row costs zero additional cluster round trips.
  def test_the_owner_row_rides_the_same_single_role_read
    role = ha_role(priority: 2_000, auto_failback_type: 1, window_start: SENTINEL, window_end: SENTINEL,
                   preferred: ['node1'])
    roles = RolesDouble.new([role])
    cr = build_cr(ContractFogDouble.new(roles))

    registration = cr.vm_registration(ha_vm, with_owners: true)
    ha = cr.cluster_ha_settings(ha_vm)

    assert_equal :clustered, registration.state
    assert_equal 'node1', ha.preferred_owners_label
    assert_equal 1, roles.calls,
                 'the owner row adds a field to the read the page already makes, not a read of its own'
  end

  def test_a_machine_the_cluster_does_not_own_gets_no_ha_section
    role = ha_role(id: OTHER, priority: 2_000, auto_failback_type: 1, window_start: SENTINEL, window_end: SENTINEL)
    cr = build_cr(ContractFogDouble.new(RolesDouble.new([role])))

    ha = cr.cluster_ha_settings(ha_vm)

    assert_not_predicate ha, :found?, 'a role for another machine says nothing about this one'
    assert_nil ha.priority_label
  end

  def test_a_cluster_that_could_not_answer_gets_no_ha_section
    cr = build_cr(FogDouble.new(RaisingRolesDouble.new))

    ha = cr.cluster_ha_settings(ha_vm)

    assert_not_predicate ha, :found?,
                         'the unknown verdict belongs to the Registration column; the HA section says nothing'
    assert_nil ha.priority_label
  end

  def test_a_stand_alone_endpoint_gets_no_ha_section
    cr = build_cr(NonClusterFogDouble.new(RolesDouble.new([])))

    assert_not_predicate cr.cluster_ha_settings(ha_vm), :found?,
                         'no cluster, no cluster knobs — the column already says Stand-alone'
  end

  # A resource already known stand-alone answers the show page's HA question
  # without a single wire read: no probe, no flap pause, no role enumeration.
  # The short-circuit is for the answer the page already HOLDS — a cold
  # verdict still probes once, memoised (the test above).
  def test_a_known_stand_alone_resource_never_reaches_the_wire_for_its_ha_rows
    roles = RolesDouble.new([ha_role(priority: 2_000, auto_failback_type: 1,
                                     window_start: 0, window_end: 0)])
    fog = NonClusterFogDouble.new(roles)
    fog.stubs(:supports_clusters?).raises('the gate must not be asked of a known stand-alone resource')
    cr = build_cr(fog)
    cr.stubs(:cached_cluster_verdict).returns(false)

    assert_not_predicate cr.cluster_ha_settings(ha_vm), :found?
    assert_equal 0, roles.calls, 'the role listing never ran'
  end

  def test_a_machine_without_an_id_gets_no_ha_section
    cr = build_cr(ContractFogDouble.new(RolesDouble.new([])))

    assert_not_predicate cr.cluster_ha_settings(VmDouble.new(id: nil, name: 'ghost')), :found?
  end

  def test_the_ha_rows_share_the_registration_join_for_exactly_one_role_read
    role = ha_role(priority: 2_000, auto_failback_type: 1, window_start: SENTINEL, window_end: SENTINEL)
    roles = RolesDouble.new([role])
    cr = build_cr(ContractFogDouble.new(roles))

    registration = cr.vm_registration(ha_vm, with_owners: true)
    ha = cr.cluster_ha_settings(ha_vm)

    assert_equal :clustered, registration.state
    assert_predicate ha, :found?
    assert_equal [{ vm_id: ha_vm.id }], roles.filters, 'one read, filtered to this machine'
    assert_equal 1, roles.calls,
                 'one page render reads the cluster role listing exactly once, whichever columns consume it'
  end
end
