# frozen_string_literal: true

require 'test_helper'

# automatic failback — the one High Availability setting a cluster accepts as a
# WRITE on a virtual machine role (AutoFailbackType sticks; priority, window and
# owners refuse). The plugin surface is deliberately as wide as that contract
# and no wider:
#
#   1. the create form can ASK for it (a checkbox); when asked, the plugin
#      writes it once, after the proven role add, on the client the machine was
#      built on at the identity the ladder resolved — the exact the contract routing
#      rule the role Add itself obeys, because the failback write is the same
#      class of cluster write against the same owner;
#   2. asking when the cluster answer says the setting cannot land refuses
#      BEFORE the wire: no cluster (nothing to fail back), no role (ha_enabled
#      opted out — failback on a role-less machine is a knob on nothing), and a
#      fog without the failback request (this plugin does not silently drop a
#      setting the operator asked for — the whole fork refuses rather than
#      pretends);
#   3. a refused write is not a warning: it fails the create, and the existing
#      strand rollback (the role this strand provably added, then the
#      machine) runs, because a machine delivered without the HA setting it
#      was ordered with is exactly the silent half-success this codebase
#      refuses everywhere else;
#   4. the Registration column DISPLAYS what the cluster reports for clustered
#      machines — on, off, or nothing at all when the fog is too old or the
#      property never arrived, because an absent field is not an "off" (the
#      same nil-is-not-false rule fog's own model answers with);
#   5. the Edit Host surface carries the same ask: the form renders the toggle
#      only where a role answers, the projection feeds core's change-detect
#      the cluster's answer, and the save writes the role once — an untouched
#      toggle spends nothing, a machine without a role refuses, and an unreported
#      answer makes an explicit uncheck a one-time write that ends the silence.
class HypervAutoFailbackTest < ActiveSupport::TestCase
  HOST = 'node1'
  CR_URL = "http://#{HOST}:5985/wsman".freeze
  VOL1 = 'C:\ClusterStorage\Volume1'
  VM_NAME = 'failback-row'
  VM_ID = 'ab0cdba7-6c16-41a0-819c-352a9b08aeb0'
  NODE = 'NODE2'
  NODE_IP = '192.0.2.67'
  VM_WEB01 = '3323c48a-a1bb-4609-b25d-b02013bc701f'
  CSV = 'C:\ClusterStorage\Volume1'

  # One shared log so a test can see WHICH client received which cluster write,
  # and whether the machine was even built.
  class WriteLog
    attr_reader :entries

    def initialize
      @entries = []
    end

    def record(service_tag, method, kwargs = {})
      @entries << { service: service_tag, method: method }.merge(kwargs)
    end

    def methods_of(service_tag)
      entries.filter_map { |e| e[:method] if e[:service] == service_tag }
    end
  end

  # The machine fog builds — same identity trap as the the contract suite: the host's
  # create answer merges ComputerName (the node's own name) back over the model.
  # This one also records the rollback calls the failed-create rescue makes,
  # so "the refused write rolled the strand back" is an observable fact.
  class FailbackVm
    attr_accessor :switch_name_resolver, :path, :computer_name
    attr_reader :id, :name, :new_attributes, :destroyed, :stopped, :teardown_kwargs

    def initialize(attributes, answer_name, log)
      @new_attributes = (attributes || {}).dup
      @answer_name = answer_name
      @computer_name = @new_attributes[:computer_name]
      @id = VM_ID
      @name = @new_attributes[:name]
      @log = log
      @stopped = false
      @destroyed = false
      @teardown_kwargs = nil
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

    def network_adapters
      @network_adapters ||= Struct.new(:rows) { def all(_opts = {}) = rows }.new([])
    end

    def start; end

    def stop(**_kwargs)
      @stopped = true
    end

    # The refusal lands at the failback ride — before the start step — and the
    # fused teardown is the rollback's one shell: the role comes off, the stop
    # rides the script, the machine is un-built.
    def teardown(**kwargs)
      @teardown_kwargs = kwargs
      @destroyed = true
    end

    def state
      :Off
    end

    def hard_drives
      []
    end

    def destroy(*, **)
      @destroyed = true
    end
  end

  class FailbackServers
    def initialize(answer_name, log)
      @answer_name = answer_name
      @log = log
      @loaded = []
    end

    def new(attributes = nil)
      @built = FailbackVm.new(attributes, @answer_name, @log)
      @log.record(@tag, :servers_new)
      @built
    end

    # The compound's rehydrate: the answer's rows become the machine model.
    def load(rows)
      @loaded = Array(rows).map { |row| FailbackVm.new(row, @answer_name, @log) }
    end

    attr_accessor :tag
    attr_reader :built, :loaded
  end

  # A fog client on the the contract gem: records the role add and the failback write
  # under its own service tag. failback_error makes the write answer the way a
  # refusing cluster does, with fog's own error class.
  class CapableFog
    attr_reader :servers, :compound_calls

    def initialize(service_tag, log, answer_name, failback_error: nil)
      @service_tag = service_tag
      @log = log
      @failback_error = failback_error
      @servers = FailbackServers.new(answer_name, log)
      @servers.tag = service_tag
      @compound_calls = []
    end

    # The compound create: one call composes the whole machine.
    def new_vm_compound(**attrs)
      @compound_calls << attrs
      @log.record(@service_tag, :compound)
      { vm: { id: VM_ID, name: attrs[:name], state: 'Off' },
        network_adapters: [], hard_drives: [], role_added: false }
    end

    def add_cluster_virtual_machine_role(**kwargs)
      @log.record(@service_tag, :add_role, kwargs)
      true
    end

    def set_cluster_virtual_machine_role_auto_failback(**kwargs)
      @log.record(@service_tag, :failback, kwargs)
      raise @failback_error if @failback_error

      true
    end
  end

  def build_cr(answer_name: NODE, failback_error: nil, clusterized: true)
    log = WriteLog.new
    endpoint = CapableFog.new(:endpoint, log, answer_name)
    node = CapableFog.new(:node, log, answer_name, failback_error: failback_error)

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
    cr.stubs(:clusterize?).returns(clusterized)
    cr.stubs(:readback_finds_role?).returns([true, nil])
    [cr, log, node]
  end

  def create_attrs(extra = {})
    { name: VM_NAME, cluster_name: 'mock-cluster', start: '0', generation: 2,
      memory_startup: '512', processor_count: '1',
      dynamic_memory_enabled: '0', notes: 'failback' }.merge(extra)
  end

  # ---- the create side: the write rides the role add's routing -----------------

  def test_a_checked_node_routed_create_writes_the_failback_where_the_role_add_ran
    cr, log, = build_cr
    cr.create_vm(create_attrs(computer_name: NODE, auto_failback: 'true'))

    writes = log.entries.select { |e| e[:method] == :failback }
    assert_equal 1, writes.size, 'the failback write is sent exactly once per create'
    write = writes.first
    assert_equal :node, write[:service],
                 'the failback is the same class of cluster write as the role Add and rides the ' \
                 'same client: the endpoint client refuses a bare node name its set never dialled'
    assert_equal NODE_IP, write[:computer_name],
                 'the identity is the address the ladder resolved for the machine, not the name ' \
                 'the host merge wrote back over the model'
    assert_equal VM_ID, write[:id]
    assert_equal true, write[:auto_failback],
                 'the fog contract takes exactly the boolean; a form string would be refused there'

    add_index = log.entries.index { |e| e[:method] == :add_role }
    write_index = log.entries.index { |e| e[:method] == :failback }
    assert add_index < write_index, 'failback is written only after the role add ran'
  end

  def test_a_checked_self_rung_create_writes_the_failback_on_the_endpoint
    cr, log, = build_cr(answer_name: HOST)
    cr.create_vm(create_attrs(auto_failback: 'true'))

    writes = log.entries.select { |e| e[:method] == :failback }
    assert_equal 1, writes.size
    write = writes.first
    assert_equal :endpoint, write[:service]
    assert_equal HOST, write[:computer_name],
                 'the self rung keeps the model name the endpoint itself answers, exactly as the ' \
                 'role add does'
  end

  def test_an_unchected_create_never_writes_failback
    cr, log, = build_cr
    cr.create_vm(create_attrs(computer_name: NODE))

    assert_empty log.methods_of(:node).grep(:failback) + log.methods_of(:endpoint).grep(:failback),
                 'the setting is opt-in: an unchecked box changes nothing on the cluster'
    assert_includes log.methods_of(:node), :add_role, 'the create itself went through'
  end

  def test_a_false_flag_never_writes_failback
    cr, log, = build_cr
    cr.create_vm(create_attrs(computer_name: NODE, auto_failback: 'false'))

    assert_empty log.methods_of(:node).grep(:failback) + log.methods_of(:endpoint).grep(:failback),
                 'unchecked and explicitly-off both mean "leave the cluster default"; the form ' \
                 'cannot tell them apart and neither may write'
  end

  # ---- the pre-wire refusals: a checked box that cannot land says so early -----

  def test_a_checked_standalone_create_is_refused_before_anything_is_built
    cr, log, = build_cr
    attrs = create_attrs(auto_failback: 'true')
    attrs.delete(:cluster_name)

    assert_raises(ForemanHyperv::OperationRefused) { cr.create_vm(attrs) }

    assert_empty log.entries,
                 'a machine with no cluster has no failback to set; saying so must not cost a ' \
                 'wire round trip and a rollback'
  end

  def test_a_checked_create_that_opted_out_of_the_role_is_refused_before_anything_is_built
    cr, log, = build_cr(clusterized: false)

    assert_raises(ForemanHyperv::OperationRefused) { cr.create_vm(create_attrs(auto_failback: 'true')) }

    assert_empty log.entries,
                 'failback on a role-less machine is a knob on nothing: ha_enabled=0 with the box ' \
                 'checked is a contradiction, refused, not one of them silently dropped'
  end

  # ---- the refused write fails the create, with the proven rollback -------------

  def test_a_refused_failback_fails_the_create_and_rolls_back_the_role_and_machine
    refusal = Fog::Hyperv::Errors::RolePropertyWriteRefused.new(
      'the cluster refused the automatic-failback setting (Unable to save property changes)'
    )
    cr, log, node = build_cr(failback_error: refusal)

    assert_raises(Fog::Hyperv::Errors::RolePropertyWriteRefused) do
      cr.create_vm(create_attrs(computer_name: NODE, auto_failback: 'true'))
    end

    assert_includes log.methods_of(:node), :add_role, 'the role really was added before the refusal'
    machine = node.servers.loaded.first
    assert machine.teardown_kwargs,
           'a machine delivered without the HA setting it was ordered with is not half-shipped: ' \
           'the fused teardown is the rollback'
    assert_equal true, machine.teardown_kwargs[:remove_cluster_role],
                 'the role provably added by this strand comes off'
    assert_equal true, machine.teardown_kwargs[:underlying],
                 'a clean rollback removes the folder too — the script’s own guards decide it'
  end

  # ---- the Registration column: what the cluster reports ----------------------

  RoleDouble = Struct.new(:name, :virtual_machine_id, :owner_node, :auto_failback, keyword_init: true)

  class RolesDouble
    def initialize(roles)
      @roles = roles
    end

    def all(_filters = nil)
      @roles
    end
  end

  class DisplayFog
    def initialize(roles_collection)
      @roles_collection = roles_collection
    end

    def cluster_virtual_machine_roles
      @roles_collection
    end

    def supports_clusters?
      true
    end

    # Present: this fog answers the the contract contract, so the column may display it.
    def set_cluster_virtual_machine_role_auto_failback(**_kwargs)
      true
    end
  end

  VmDouble = Struct.new(:id, :name, :path, :computer_name, keyword_init: true)

  def display_cr(fog)
    cr = ForemanHyperv::Hyperv.new(name: 'test-cr', url: CR_URL, user: 'u', password: 'p')
    cr.stubs(:client).returns(fog)
    cr
  end

  def clustered_vm
    VmDouble.new(id: VM_WEB01, name: 'web-vm01.example.com', path: "#{CSV}\\web-vm01.example.com")
  end

  def role_with(auto_failback)
    RoleDouble.new(name: "Virtual Machine #{clustered_vm.name}", virtual_machine_id: VM_WEB01,
                   owner_node: 'NODE2', auto_failback: auto_failback)
  end

  def test_a_clustered_machine_with_failback_on_says_so
    role = role_with(true)
    registration = display_cr(DisplayFog.new(RolesDouble.new([role]))).vm_registration(clustered_vm)

    assert_equal true, registration.auto_failback
    assert_includes registration.label, 'automatic failback on',
                    'the operator reading this row decides failover behaviour from it; the column ' \
                    'says what the cluster REPORTS, in the same breath as the owner'
  end

  def test_a_clustered_machine_with_failback_off_says_so
    role = role_with(false)
    registration = display_cr(DisplayFog.new(RolesDouble.new([role]))).vm_registration(clustered_vm)

    assert_equal false, registration.auto_failback
    assert_includes registration.label, 'automatic failback off'
  end

  def test_a_role_that_never_reported_the_property_displays_no_failback_word_at_all
    role = role_with(nil)
    registration = display_cr(DisplayFog.new(RolesDouble.new([role]))).vm_registration(clustered_vm)

    assert_nil registration.auto_failback,
               'an unreported property is not an "off" — the same nil-is-not-false rule the fog ' \
               'model answers with'
    assert_equal 'Clustered — owner NODE2', registration.label,
                 'with nothing reported the column is byte-identical to the legacy answer'
  end

  # ---- the form object: the checkbox is answered without a wire -----------------

  def test_the_fog_machine_answers_the_failback_checkbox_itself_nil_and_assignable
    # The create form renders its Automatic failback checkbox through the fog
    # Server object (checkbox_f reads f.object.auto_failback). The cluster's
    # REPORTED value lives on the cluster role, not on the machine — this
    # accessor exists so the form can render a create-time request without the
    # machine pretending to know the cluster's answer: fresh it is nil (the
    # box renders unchecked), it survives mass assignment, and none of that
    # costs a wire round trip. Before this accessor existed the create form
    # 500'd for every compute resource: the fog Server simply had no such
    # method, and the checkbox hit it at render time.
    server = Fog::Hyperv::Compute::Server.new
    assert_nil server.auto_failback, 'a machine that was never asked has no failback claim'

    assigned = Fog::Hyperv::Compute::Server.new(auto_failback: 'true')
    assert_equal 'true', assigned.auto_failback,
                 'the form value survives the model, for the plugin to read out of attr — ' \
                 'the write itself rides the cluster-role request, never the machine model'
  end

  def test_the_other_registration_states_never_mention_failback
    standalone = VmDouble.new(id: 'cccc1111-2222-3333-4444-555566667777', name: 'plain.example.com',
                              path: 'C:\VMs\plain.example.com', computer_name: HOST)
    fog = DisplayFog.new(RolesDouble.new([]))

    [standalone, VmDouble.new(id: 'dddd1111-2222-3333-4444-555566667777', name: 'left.example.com',
                              path: "#{CSV}\\left.example.com", computer_name: HOST)].each do |vm|
      registration = display_cr(fog).vm_registration(vm)

      assert_nil registration.auto_failback
      assert_not_includes registration.label, 'failback',
                          'failback is a property of a cluster role; rows without one have nothing ' \
                          'to report and must not look half-filled'
    end
  end

  # ---- the edit surface: the Edit Host toggle writes the role ---------------------

  # The edit fog answers the role reads the registration gate runs and RECORDS
  # every failback write, so "an untouched save spends nothing" is observable.
  class EditFog
    attr_reader :writes

    def initialize(roles, write_error: nil)
      @roles_collection = RolesDouble.new(roles)
      @write_error = write_error
      @writes = []
    end

    def cluster_virtual_machine_roles
      @roles_collection
    end

    def supports_clusters?
      true
    end

    def set_cluster_virtual_machine_role_auto_failback(**kwargs)
      @writes << kwargs
      raise @write_error if @write_error

      true
    end
  end

  def edit_cr(fog)
    cr = display_cr(fog)
    cr.stubs(:validate_interfaces)
    cr.stubs(:validate_volumes)
    cr.stubs(:validate_placement!)
    vm = stub('vm', id: VM_WEB01, name: 'web-vm01.example.com', path: "#{CSV}\\web-vm01.example.com",
                    computer_name: NODE, dirty?: false, attributes: {},
                    dynamic_memory_enabled: false, generation: :BIOS)
    vm.stubs(:processor_count=)
    vm.stubs(:notes=)
    vm.stubs(:memory_startup=)
    cr.stubs(:find_vm_for_change).returns(vm)
    cr
  end

  def edit_attr(value)
    attrs = { name: 'web-vm01.example.com', memory_startup: '512', processor_count: '1', notes: 'failback' }
    attrs[:auto_failback] = value unless value.nil?
    attrs
  end

  def test_an_edit_host_toggle_writes_the_failback_once
    fog = EditFog.new([role_with(false)])
    cr = edit_cr(fog)

    cr.save_vm(VM_WEB01, edit_attr('true'))

    assert_equal 1, fog.writes.size
    write = fog.writes.first
    assert_equal VM_WEB01, write[:id]
    assert_equal true, write[:auto_failback]
    assert_nil write[:computer_name],
               'failback is pure cluster state: the role write rides the endpoint client, ' \
               'the same routing every role read obeys'
  end

  def test_an_edit_host_that_changes_nothing_writes_no_failback
    fog = EditFog.new([role_with(false)])
    cr = edit_cr(fog)

    cr.save_vm(VM_WEB01, edit_attr('false'))

    assert_empty fog.writes, 'an untouched checkbox is not an ask: the cluster already answers off'

    fog_on = EditFog.new([role_with(true)])
    cr_on = edit_cr(fog_on)
    cr_on.save_vm(VM_WEB01, edit_attr('true'))

    assert_empty fog_on.writes, 'nor is re-confirming an on answer'
  end

  def test_an_unreported_answer_makes_an_explicit_uncheck_a_one_time_write
    fog = EditFog.new([role_with(nil)])
    cr = edit_cr(fog)

    cr.save_vm(VM_WEB01, edit_attr('false'))

    assert_equal 1, fog.writes.size
    assert_equal false, fog.writes.first[:auto_failback],
                 'nil is not false: the explicit uncheck makes the answer explicit once, and ' \
                 'the next untouched edit compares equal and spends nothing'
  end

  def test_an_edit_host_failback_ask_on_a_machine_without_a_role_refuses
    fog = EditFog.new([])
    cr = edit_cr(fog)

    error = assert_raises(ForemanHyperv::OperationRefused) { cr.save_vm(VM_WEB01, edit_attr('true')) }

    assert_includes error.message, 'Automatic failback'
    assert_empty fog.writes, 'failback is a property of the role: with no role there is nothing to set'
  end

  def test_an_edit_host_failback_ask_on_a_confident_stand_alone_refuses
    fog = EditFog.new([])
    cr = edit_cr(fog)
    cr.stubs(:cluster_role_with_owners).returns(:not_a_cluster)

    assert_raises(ForemanHyperv::OperationRefused) { cr.save_vm(VM_WEB01, edit_attr('true')) }

    assert_empty fog.writes, 'a confident stand-alone endpoint has no role to carry failback'
  end

  def test_a_refused_failback_write_fails_the_save_with_the_clusters_own_words
    refusal = Fog::Hyperv::Errors::RolePropertyWriteRefused.new(
      'the cluster refused the automatic-failback setting (Unable to save property changes)'
    )
    fog = EditFog.new([role_with(false)], write_error: refusal)
    cr = edit_cr(fog)

    error = assert_raises(ForemanHyperv::OperationRefused) { cr.save_vm(VM_WEB01, edit_attr('true')) }

    assert_includes error.message, 'automatic-failback',
                    'the cluster\'s own refusal words ride as-is — sanitized, not wrapped'
  end

  # ---- change-detect: the projection key the orchestration compares ----------------

  def test_change_detect_sees_the_toggle_and_nothing_else
    fog = EditFog.new([])
    cr = edit_cr(fog)

    assert cr.update_required?({ auto_failback: false }, { auto_failback: 'true' }),
           'the projection carries the cluster\'s answer; the form carries the ask'
    assert_not cr.update_required?({ auto_failback: false }, { auto_failback: 'false' }),
               'an untouched checkbox compares equal'
    assert cr.update_required?({ auto_failback: nil }, { auto_failback: 'true' }),
           'an unreported answer is not an off: the first on ask schedules the update'
  end

  def test_the_projection_carries_the_clusters_answer_under_the_same_condition
    fog = EditFog.new([role_with(true)])
    cr = edit_cr(fog)
    cr.stubs(:cluster_preferred_owners_for).returns(nil)
    vm = stub('vm', id: VM_WEB01, name: 'web-vm01.example.com', path: "#{CSV}\\web-vm01.example.com",
                    attributes: { id: VM_WEB01, name: 'web-vm01.example.com' },
                    hard_drives: [], interfaces: [],
                    foreman_firmware_type: 'uefi', tpm_enabled: false)
    vm.stubs(:load_display_summary!)

    attrs = cr.vm_compute_attributes(vm)

    assert_equal true, attrs[:auto_failback],
                 'the edit form\'s change-detect compares the cluster\'s answer against the ask'
  end

  def test_the_projection_names_no_failback_for_a_machine_without_a_role
    fog = EditFog.new([])
    cr = edit_cr(fog)
    cr.stubs(:cluster_preferred_owners_for).returns(nil)
    vm = stub('vm', id: VM_WEB01, name: 'web-vm01.example.com', path: "#{CSV}\\web-vm01.example.com",
                    computer_name: NODE,
                    attributes: { id: VM_WEB01, name: 'web-vm01.example.com' },
                    hard_drives: [], interfaces: [],
                    foreman_firmware_type: 'uefi', tpm_enabled: false)
    vm.stubs(:load_display_summary!)

    attrs = cr.vm_compute_attributes(vm)

    assert_nil attrs[:auto_failback],
               'the form renders the control only where a role answers; the projection must ' \
               'not name a key the form never submits'
  end
end
