# frozen_string_literal: true

require 'test_helper'
require 'active_support/test_case'
require 'logger'

# The gate raises the app's error class; the test harness loads the plugin lib
# only, so the constant is stubbed when the app class is not loaded (the same
# guard input_validation_test.rb carries — the raise and the assertion read the
# same constant, whichever definition is live).
unless ForemanHyperv.const_defined?(:UnsafeIdentifier)
  ForemanHyperv.const_set(:UnsafeIdentifier, Class.new(StandardError))
end

# The Host::Managed-side compute-orchestration contract, pinned on a plain
# double: core's orchestration acts on exactly the return values these methods
# answer, so a falsy super must propagate, a raising interface sync must answer
# false — the old code filed the failure and then answered true, and
# orchestration committed the next task on an update that never finished — and
# the SCVMM async create must defer core's synchronous NIC match and premature
# power-on until the job wait reconciles the machine.
#
# The concern is PREPENDED onto the double, exactly as the engine prepends
# it onto Host::Managed: `super` inside the concern reaches the double's own
# methods, and the test sets what core would answer.
class HypervHostComputeUpdateTest < ActiveSupport::TestCase
  class FakeComputeResource
    attr_writer :scvmm

    def to_s
      'test-cr'
    end

    def scvmm_management?
      @scvmm == true
    end
  end

  # The create answer's fog object as the deferral gate sees it: the transient
  # job id is what separates an async create from a synchronous one.
  class FakeScvmmServer
    attr_reader :scvmm_job_id
    attr_accessor :scvmm_planned_macs

    def initialize(job_id)
      @scvmm_job_id = job_id
      @scvmm_planned_macs = nil
    end
  end

  # A Foreman NIC record as the row filter resolves it: the identity is the
  # record's id, and the predicate is the one hyperv_sync_interfaces uses.
  # The MAC legs carry the write-back's shape: the address, its writer, and
  # the save! the landed MAC records.
  class FakeNicRecord
    attr_reader :id, :mac, :compute_attributes

    def initialize(id, physical: true, mac: nil, identity: nil, removed: false, primary: false,
                   compute_attributes: nil)
      @id = id
      @removed = removed
      @primary = primary
      @compute_attributes = compute_attributes || (identity ? { 'identity' => identity } : {})
      @physical = physical
      @mac = mac
      @saved = false
    end

    def physical?
      @physical
    end

    def marked_for_destruction?
      @removed
    end

    def primary?
      @primary
    end

    def provision?
      false
    end

    def mac=(value)
      @mac = value
      @saved = false
    end

    def save!
      @saved = true
      true
    end

    def saved?
      @saved
    end
  end

  class FakeHost
    prepend ForemanHyperv::HostManagedExtensions

    attr_accessor :provider, :compute_resource, :name, :sync_error, :vm, :provision_method, :uuid, :managed,
                  :compute_object
    attr_writer :interfaces, :super_answer, :new_record
    attr_reader :failures, :updated, :assigned, :mac_match_ran, :power_up_ran

    def initialize
      @failures = []
      @super_answer = true
      @mac_match_ran = false
      @power_up_ran = false
      @new_record = false
    end

    # Core's setComputeUpdate stand-in: the answer the double is set to.
    # rubocop:disable-next Naming/MethodName
    def setComputeUpdate
      @super_answer
    end

    # Core's create-path hooks as stand-ins: the deferral tests assert which
    # side — the override or core's super — actually answered.
    def match_macs_to_nics(*)
      @mac_match_ran = true
      @super_answer
    end

    # rubocop:disable-next Naming/MethodName
    def setComputePowerUp
      @power_up_ran = true
      @super_answer
    end

    # Core's failure recorder: it answers false, and that false is a
    # contract — orchestration rolls back on it.
    def failure(message, _exception = nil)
      @failures << message
      false
    end

    # ActiveRecord's update stand-in: records what super would receive.
    def update(attributes = {})
      @updated = attributes
      true
    end

    # ActiveRecord's attributes= stand-in — the REST update's entry point (the
    # API assigns through the alias, never through update). The concern's
    # attributes= override runs before this and records what super receives.
    def attributes=(attrs)
      @assigned = attrs
    end

    def managed?
      managed == true
    end

    # ActiveRecord's new_record?: the create guard reads it.
    def new_record?
      @new_record
    end

    # The concern's sync and the row filter both read the host's interfaces;
    # an empty list answers before any further read, and a raised error is
    # the failure the sync contract pins.
    def interfaces
      raise @sync_error if @sync_error

      @interfaces ||= []
    end

    def logger
      @logger ||= Logger.new(File::NULL)
    end

    # The concern's failure message is localized; the double answers the
    # msgid unchanged, the way an untranslated catalog would.
    def _(text)
      text
    end
  end

  def build_host(provider: 'Hyper-V', super_answer: true)
    host = FakeHost.new
    host.provider = provider
    host.compute_resource = FakeComputeResource.new
    host.name = 'web01.example.com'
    host.super_answer = super_answer
    host
  end

  # ---- setComputeUpdate: the return value IS the contract ----------------------

  def test_a_falsy_super_propagates_and_the_sync_never_runs
    host = build_host(super_answer: false)
    # A sync that would raise if it ran: a recorded failure proves it ran.
    host.sync_error = ArgumentError.new('the sync must not run')

    assert_equal false, host.setComputeUpdate
    assert_empty host.failures,
                 'a failed super is a failed update; syncing interfaces on top of it ' \
                 'and answering true told orchestration to continue'
  end

  def test_a_raising_sync_answers_false_and_files_the_failure
    host = build_host
    host.sync_error = ArgumentError.new('no matching interface')

    assert_equal false, host.setComputeUpdate
    assert_equal 1, host.failures.size
    assert_includes host.failures.first, 'no matching interface'
  end

  def test_a_hyper_v_host_with_a_good_sync_answers_true
    host = build_host

    assert_equal true, host.setComputeUpdate
    assert_empty host.failures
  end

  # ---- the MAC addresses an SCVMM save wrote ------------------------------------

  SavedMachine = Struct.new(:scvmm_written_adapters)
  SavedNic = Struct.new(:mac, :compute_attributes, :fresh, :saved) do
    def physical?
      true
    end

    def new_record?
      fresh
    end

    def marked_for_destruction?
      false
    end

    def save!
      self.saved = true
    end
  end

  def saved_host(written, *nics)
    host = build_host(super_answer: SavedMachine.new(written))
    host.interfaces = nics

    assert_equal true, host.setComputeUpdate, host.failures.inspect
    host
  end

  def test_a_mac_from_a_pool_is_stored_on_the_new_interface
    stated = SavedNic.new('00:16:d3:cc:00:1c', {}, true)
    blank = SavedNic.new('', { 'mac_address_pool_id' => 'pool-1' }, true)
    saved_host([{ action: 'add', id: 'a-1', mac_address: '00:16:D3:CC:00:2B', from_pool: true },
                { action: 'add', id: 'a-2', mac_address: '00:16:d3:cc:00:1c', from_pool: false }], stated, blank)

    assert_equal ['00:16:d3:cc:00:2b', { 'mac_address_pool_id' => 'pool-1', 'identity' => 'a-1' }, true],
                 [blank.mac, blank.compute_attributes, blank.saved]
    assert_equal ['00:16:d3:cc:00:1c', { 'identity' => 'a-2' }, true],
                 [stated.mac, stated.compute_attributes, stated.saved]
  end

  def test_a_mac_written_to_an_existing_adapter_replaces_the_stored_one
    other = SavedNic.new('00:16:d3:cc:00:1a', { 'identity' => 'a-1' }, false)
    nic = SavedNic.new('00:16:d3:cc:00:1b', { 'identity' => 'a-2', 'mac_address' => '00:16:d3:cc:00:2b',
                                              'mac_address_pool_id' => 'pool-1' }, false)
    saved_host([{ action: 'set', id: 'A-2', mac_address: '00:16:d3:cc:00:2b', from_pool: false }], other, nic)

    assert_equal '00:16:d3:cc:00:2b', nic.mac
    assert_equal %w[identity], nic.compute_attributes.keys, 'an answered request must not hide a later change'
    assert_nil other.saved, 'the other interface is not touched'
  end

  def test_other_providers_pass_the_super_answer_through
    host = build_host(provider: 'Libvirt', super_answer: false)
    host.sync_error = ArgumentError.new('the sync must not run')

    assert_equal false, host.setComputeUpdate
    assert_empty host.failures
  end

  # ---- update / hyperv_add_attributes: either key spelling is the submission ---

  def test_update_copies_interface_rows_into_the_compute_side_under_either_key
    ['compute_attributes', :compute_attributes].each do |outer_key|
      host = build_host
      attributes = { outer_key => {},
                     'interfaces_attributes' => { '0' => { 'switch_name' => 'vSwitch0' } } }

      host.update(attributes)

      compute = attributes[outer_key]
      assert_equal({ '0' => { 'switch_name' => 'vSwitch0' } }, compute['interfaces_attributes'],
                   "#{outer_key.inspect}: the compute side must see the rows the form posted")
    end
  end

  def test_update_without_interface_rows_leaves_the_payload_alone
    host = build_host
    attributes = { 'compute_attributes' => { 'memory_startup' => 1 } }

    host.update(attributes)

    assert_equal({ 'memory_startup' => 1 }, attributes['compute_attributes'])
  end

  def test_other_providers_skip_the_copy_entirely
    host = build_host(provider: 'Libvirt')
    attributes = { 'compute_attributes' => { 'memory_startup' => 1 },
                   'interfaces_attributes' => { '0' => { 'switch_name' => 'vSwitch0' } } }

    host.update(attributes)

    assert_equal({ 'memory_startup' => 1 }, attributes['compute_attributes'],
                 "the copy is the plugin's; other providers' payloads stay theirs")
  end

  # ---- the copy is the adapter's copy: only physical interfaces ride -------

  # BMC, bond, bridge and virtual (VLAN-alias) rows carry no Hyper-V adapter.
  # Copying them used to hand them to the save path, which grew one adapter
  # per row on every edit — five edits, five extra adapters on a running Gen 2
  # machine. A row with a Foreman id is resolved to its record and asked the
  # same physical? question the sync asks; a new row must name itself a
  # managed interface and not declare itself virtual.
  def test_only_physical_rows_reach_the_compute_side
    host = build_host
    host.interfaces = [FakeNicRecord.new('nic-1'), FakeNicRecord.new('bmc-1', physical: false)]
    attributes = { 'compute_attributes' => {},
                   'interfaces_attributes' => {
                     '0' => { 'id' => 'nic-1', 'identifier' => 'net0' },
                     '1' => { 'id' => 'bmc-1', 'type' => 'Nic::BMC' },
                     '2' => { 'type' => 'Nic::Bond' },
                     '3' => { 'type' => 'Nic::Managed', 'virtual' => 'true', 'attached_to' => 'net0' },
                     '4' => { 'type' => 'Nic::Managed' },
                     '5' => { 'identifier' => 'net1' },
                     '6' => { 'id' => 'ghost-9' }
                   } }

    host.update(attributes)

    copied = attributes['compute_attributes']['interfaces_attributes']
    assert_equal %w[0 1 2], copied.keys,
                 'the physical row, the new managed row, and the row that names no type — re-indexed ' \
                 'DENSELY the way fog builds them; BMC, bond, virtual alias, and the unresolvable id stay out'
  end

  # The leak class the review found: the form's row partials and the API's STI
  # injection carry keys the validation gate does not know (type, subnet6_id,
  # virtual, link, mtu) — a row wearing one used to refuse the whole Edit Host
  # save. The compute-side copy carries only gate-known keys; the form-facing
  # labels (tag, attached_to) stay on the host side.
  def test_the_wire_row_drops_the_keys_the_gate_does_not_know
    host = build_host
    host.interfaces = [FakeNicRecord.new('nic-1')]
    attributes = { 'compute_attributes' => {},
                   'interfaces_attributes' => { '0' => { 'id' => 'nic-1', 'type' => 'Nic::Managed',
                                                         'subnet6_id' => 3, 'virtual' => 'false',
                                                         'link' => 'true', 'mtu' => 9000,
                                                         'switch_name' => 'vSwitch0', 'tag' => 'red',
                                                         'attached_to' => 'net0' } } }

    host.update(attributes)

    row = attributes['compute_attributes']['interfaces_attributes']['0']
    assert_equal({ 'id' => 'nic-1', 'switch_name' => 'vSwitch0' }, row,
                 'the wire keeps the gate-known keys and drops every form-facing one')
  end

  # SCVMM: Foreman's own MAC rides the wire row as :registered_mac — the
  # explicit-MAC gate never sees :mac beside a named pool. Direct rows keep
  # :mac; their gates carry no such exclusion.
  def test_the_scvmm_wire_row_renames_the_mac_to_the_registered_vocabulary
    host = build_host
    host.compute_resource.scvmm = true
    host.interfaces = [FakeNicRecord.new('nic-1')]
    attributes = { 'compute_attributes' => {},
                   'interfaces_attributes' => { '0' => { 'id' => 'nic-1', 'mac' => '00:16:d3:cc:00:1a' } } }

    host.update(attributes)

    row = attributes['compute_attributes']['interfaces_attributes']['0']
    assert_equal({ 'id' => 'nic-1', 'registered_mac' => '00:16:d3:cc:00:1a' }, row)
  end

  def test_the_scvmm_wire_row_carries_the_mac_that_foreman_stores
    host = build_host
    host.interfaces = [FakeNicRecord.new('nic-1', mac: '00:16:d3:cc:00:1a')]
    row = { 'id' => 'nic-1', 'compute_attributes' => { 'identity' => 'a-1' } }

    stored = [true, false].map do |scvmm|
      host.compute_resource.scvmm = scvmm
      host.update(attributes = { 'compute_attributes' => {}, 'interfaces_attributes' => { '0' => row } })
      attributes['compute_attributes']['interfaces_attributes']['0']['stored_mac']
    end

    assert_equal ['00:16:d3:cc:00:1a', nil], stored, 'a direct row has no use for it'
  end

  # The stored logical switch is a create-time intent the wire may never
  # have bound: resubmitting it verbatim reads as a rebind and refuses every
  # host edit. The wire row drops a stored-equal switch and keeps a changed
  # one, so only a deliberate change reaches the edit seam's refusal.
  def test_the_scvmm_wire_row_drops_a_logical_switch_equal_to_the_stored_one
    host = build_host
    host.compute_resource.scvmm = true
    host.interfaces = [FakeNicRecord.new('nic-1', compute_attributes: { 'identity' => 'a-1',
                                                                        'logical_switch_id' => 'switch-1' })]
    attributes = { 'compute_attributes' => {},
                   'interfaces_attributes' => { '0' => { 'id' => 'nic-1',
                                                          'compute_attributes' => { 'identity' => 'a-1',
                                                                                    'vm_network_id' => 'net-1',
                                                                                    'logical_switch_id' => 'switch-1' } } } }

    host.update(attributes)

    row = attributes['compute_attributes']['interfaces_attributes']['0']
    assert_equal({ 'identity' => 'a-1', 'vm_network_id' => 'net-1' }, row['compute_attributes'],
                 'the stored switch is a resubmission, not a rebind ask')
  end

  def test_the_scvmm_wire_row_keeps_a_logical_switch_different_from_the_stored_one
    host = build_host
    host.compute_resource.scvmm = true
    host.interfaces = [FakeNicRecord.new('nic-1', compute_attributes: { 'identity' => 'a-1',
                                                                        'logical_switch_id' => 'switch-1' })]
    attributes = { 'compute_attributes' => {},
                   'interfaces_attributes' => { '0' => { 'id' => 'nic-1',
                                                          'compute_attributes' => { 'identity' => 'a-1',
                                                                                    'logical_switch_id' => 'switch-2' } } } }

    host.update(attributes)

    row = attributes['compute_attributes']['interfaces_attributes']['0']
    assert_equal 'switch-2', row['compute_attributes']['logical_switch_id'],
                 'a changed switch is an ask the edit seam must judge'
  end

  def test_the_scvmm_wire_row_drops_a_flat_logical_switch_equal_to_the_stored_one
    host = build_host
    host.compute_resource.scvmm = true
    host.interfaces = [FakeNicRecord.new('nic-1', compute_attributes: { 'identity' => 'a-1',
                                                                        'logical_switch_id' => 'switch-1' })]
    attributes = { 'compute_attributes' => {},
                   'interfaces_attributes' => { '0' => { 'id' => 'nic-1', 'logical_switch_id' => 'switch-1' } } }

    host.update(attributes)

    row = attributes['compute_attributes']['interfaces_attributes']['0']
    assert_equal({ 'id' => 'nic-1', 'identity' => 'a-1' }, row)
  end

  def test_the_direct_wire_row_keeps_a_logical_switch_equal_to_the_stored_one
    host = build_host
    host.interfaces = [FakeNicRecord.new('nic-1', compute_attributes: { 'identity' => 'a-1',
                                                                        'logical_switch_id' => 'switch-1' })]
    attributes = { 'compute_attributes' => {},
                   'interfaces_attributes' => { '0' => { 'id' => 'nic-1',
                                                          'compute_attributes' => { 'identity' => 'a-1',
                                                                                    'logical_switch_id' => 'switch-1' } } } }

    host.update(attributes)

    row = attributes['compute_attributes']['interfaces_attributes']['0']
    assert_equal 'switch-1', row['compute_attributes']['logical_switch_id'],
                 'the stored-switch drop is SCVMM-only; direct rows ride verbatim'
  end

  def test_the_direct_wire_row_keeps_the_mac_key
    host = build_host
    host.interfaces = [FakeNicRecord.new('nic-1')]
    attributes = { 'compute_attributes' => {},
                   'interfaces_attributes' => { '0' => { 'id' => 'nic-1', 'mac' => '00:16:d3:cc:00:1a' } } }

    host.update(attributes)

    row = attributes['compute_attributes']['interfaces_attributes']['0']
    assert_equal({ 'id' => 'nic-1', 'mac' => '00:16:d3:cc:00:1a' }, row)
  end

  # A sparse posting (a deleted row left a gap) re-indexes densely: the
  # compute side and fog build their rows on the same key space, so change
  # detection merges on exact keys instead of missing every gapped row.
  def test_sparse_form_rows_are_reindexed_dense
    host = build_host
    host.interfaces = [FakeNicRecord.new('nic-1'), FakeNicRecord.new('nic-2')]
    attributes = { 'compute_attributes' => {},
                   'interfaces_attributes' => { '0' => { 'id' => 'nic-1', 'switch_name' => 'sw0' },
                                                '5' => { 'id' => 'nic-2', 'switch_name' => 'sw1' } } }

    host.update(attributes)

    copied = attributes['compute_attributes']['interfaces_attributes']
    assert_equal %w[0 1], copied.keys
    assert_equal 'sw1', copied['1']['switch_name'], 'the gapped row rides its dense index'
  end

  # ---- an API row that names its interface by the Foreman id alone ------------

  MACHINE_EDIT = { 'compute_attributes' => {} }.freeze

  def stored_host(scvmm: true)
    host = build_host
    host.uuid = 'vm-1'
    host.compute_resource.scvmm = scvmm
    host.interfaces = [FakeNicRecord.new(7, mac: '00:16:d3:cc:00:1a', identity: 'a-1'), FakeNicRecord.new(8)]
    host
  end

  # The API controller assigns a hash with indifferent access, which copies what it stores.
  def rest_rows(host, rows, extra = {})
    payload = { 'interfaces_attributes' => rows }.merge(extra).with_indifferent_access
    host.attributes = payload
    payload.dig('compute_attributes', 'interfaces_attributes')
  end

  def test_a_removal_by_foreman_id_names_the_adapter_to_remove
    [true, false].each do |scvmm|
      [true, 1, '1', 'true'].each do |flag|
        rows = rest_rows(stored_host(scvmm: scvmm), [{ 'id' => 7, '_destroy' => flag }], MACHINE_EDIT)

        assert_equal '1', rows['0']['_destroy'], flag.inspect
        assert_equal 'a-1', rows['0']['identity']
      end
    end
  end

  def test_a_row_that_is_kept_is_never_read_as_a_removal
    [false, 0, '0', 'false', '', nil].each do |flag|
      rows = rest_rows(stored_host, [{ 'id' => 7, '_destroy' => flag }], MACHINE_EDIT)

      assert_not_equal '1', rows['0']['_destroy'], flag.inspect
    end
  end

  def test_a_nested_row_gets_the_stored_adapter_and_keeps_a_named_one
    rows = rest_rows(stored_host, [{ 'id' => 7, 'compute_attributes' => { 'vm_network_id' => 'net-1' } },
                                   { 'id' => 7, 'compute_attributes' => { 'identity' => 'a-9' } }], MACHINE_EDIT)

    assert_equal({ 'vm_network_id' => 'net-1', 'identity' => 'a-1' }, rows['0']['compute_attributes'])
    assert_equal({ 'identity' => 'a-9' }, rows['1']['compute_attributes'])
  end

  def test_a_flat_row_does_not_rename_the_adapter_to_the_dns_name
    rows = rest_rows(stored_host, [{ 'id' => 7, 'name' => 'web01.example.com' }], MACHINE_EDIT)

    assert_equal({ 'id' => 7, 'stored_mac' => '00:16:d3:cc:00:1a', 'identity' => 'a-1' }, rows['0'])
  end

  def test_an_interface_without_a_known_adapter_names_none
    rows = rest_rows(stored_host, [{ 'id' => 8, '_destroy' => true }], MACHINE_EDIT)

    assert_equal({ 'id' => 8, '_destroy' => '1' }, rows['0'])
  end

  def test_a_removal_without_compute_attributes_still_reaches_the_machine
    [true, false].each do |scvmm|
      rows = rest_rows(stored_host(scvmm: scvmm), [{ 'id' => 7, '_destroy' => true }])

      assert_equal %w[1 a-1], rows['0'].values_at('_destroy', 'identity')
    end
  end

  def test_a_new_mac_without_compute_attributes_still_reaches_the_machine
    { true => 'registered_mac', false => 'mac' }.each do |scvmm, key|
      rows = rest_rows(stored_host(scvmm: scvmm), [{ 'id' => 7, 'mac' => '00:16:d3:cc:00:2b' }])

      assert_equal %w[00:16:d3:cc:00:2b a-1], rows['0'].values_at(key, 'identity')
    end
  end

  def test_other_requests_without_compute_attributes_do_not_touch_the_machine
    assert_nil rest_rows(stored_host, [{ 'id' => 7, 'mac' => '00-16-D3-CC-00-1A', 'ip' => '192.0.2.7' }])
    assert_nil rest_rows(stored_host, [{ 'type' => 'Nic::Managed', 'mac' => '00:16:d3:cc:00:2b' }])
    assert_nil rest_rows(stored_host.tap { |host| host.uuid = nil }, [{ 'id' => 7, '_destroy' => true }])
  end

  # ---- Foreman's interface API ------------------------------------------------

  def test_interface_calls_that_concern_an_adapter_are_known
    host = stored_host
    [{ 'id' => 7, '_destroy' => true }, { 'id' => 7, 'mac' => '00:16:d3:cc:00:2b' },
     { 'id' => 7, 'compute_attributes' => { 'vm_network_id' => 'net-1' } },
     { 'type' => 'Nic::Managed', 'mac' => '00:16:d3:cc:00:2b' }].each do |row|
      assert host.hyperv_interface_call?(row), row.inspect
    end
  end

  def test_other_interface_calls_stay_with_foreman
    [{ 'id' => 7, 'ip' => '192.0.2.7' }, { 'id' => 7, 'mac' => '00-16-D3-CC-00-1A' }, { 'type' => 'Nic::BMC' },
     { 'type' => 'Nic::Managed', 'virtual' => true }, { 'id' => 8, '_destroy' => true }].each do |row|
      assert_not stored_host.hyperv_interface_call?(row), row.inspect
    end
    new_row = { 'type' => 'Nic::Managed' }
    assert_not stored_host.tap { |host| host.uuid = nil }.hyperv_interface_call?(new_row)
    assert_not stored_host.tap { |host| host.provider = 'Libvirt' }.hyperv_interface_call?(new_row)
  end

  def test_an_adapter_on_the_machine_is_found_by_its_mac
    adapter = Struct.new(:id, :mac).new('a-5', '00:16:d3:cc:00:2b')
    host = stored_host
    host.compute_object = Struct.new(:interfaces).new([adapter])

    assert_equal 'a-5', host.hyperv_adapter_id('00-16-D3-CC-00-2B')
    assert_nil host.hyperv_adapter_id('00:16:d3:cc:00:2c')
    assert_nil host.hyperv_adapter_id('')
    host.compute_object = nil
    assert_nil host.hyperv_adapter_id('00:16:d3:cc:00:2b'), 'the machine could not be read'
  end

  def test_removing_the_primary_interface_is_refused_before_the_machine_changes
    host = build_host
    host.managed = true
    host.interfaces = [FakeNicRecord.new(7, identity: 'a-1', removed: true, primary: true)]

    assert_equal false, host.setComputeUpdate
    assert_includes host.failures.first, 'cannot be removed'
  end

  def test_an_interface_that_never_had_an_adapter_can_be_removed
    host = build_host
    host.managed = true
    host.interfaces = [FakeNicRecord.new(8, removed: true)]
    host.define_singleton_method(:compute_object) { raise 'no adapter may be looked up for it' }

    assert_equal true, host.setComputeUpdate, host.failures.inspect
    assert_nil rest_rows(stored_host, [{ 'id' => 8, '_destroy' => true }]), 'the machine is not needed for it'
  end

  def test_an_array_submission_is_copied_under_string_indexes
    host = build_host
    attributes = { 'compute_attributes' => {},
                   'interfaces_attributes' => [{ 'type' => 'Nic::Managed',
                                                 'compute_attributes' => { 'switch_name' => 'vSwitch0' } },
                                               { 'type' => 'Nic::BMC' }] }

    host.update(attributes)

    assert_equal({ '0' => { 'compute_attributes' => { 'switch_name' => 'vSwitch0' } } },
                 attributes['compute_attributes']['interfaces_attributes'],
                 'the API posts an array; the rows ride under STRING indexes — fog keys its ' \
                 'rows with index.to_s and change-detect matches keys exactly, so an integer ' \
                 'index would strand the row from the fog side and hide the edit from it — ' \
                 'and the form-facing STI key is stripped from the compute side')
  end

  # ---- the REST path (attributes=): the same copy, on the same guard ---------

  # The REST update assigns through `attributes=` (ActiveModel's alias), never
  # through `update` — so without its own override the API path handed
  # change-detect an empty compute side and the edit seam's refusal stayed
  # unreachable. The override runs the same copy; these pin the parity, the
  # create guard, and the no-op guards.
  def test_the_rest_path_copies_the_interface_rows_into_the_compute_side
    host = build_host
    host.interfaces = [FakeNicRecord.new('nic-1')]
    row = { 'id' => 'nic-1', 'compute_attributes' => { 'logical_switch_id' => 'switch-1' } }
    attributes = { 'compute_attributes' => {}, 'interfaces_attributes' => { '0' => row } }

    host.attributes = attributes

    assert_equal({ '0' => row }, attributes['compute_attributes']['interfaces_attributes'],
                 'the REST payload must reach change-detect carrying the rows the form posted')
  end

  def test_the_rest_and_ui_paths_normalize_the_same_payload_identically
    row = { 'id' => 'nic-1', 'type' => 'Nic::Managed', 'compute_attributes' => { 'logical_switch_id' => 'switch-1' } }
    rest = build_host
    rest.interfaces = [FakeNicRecord.new('nic-1')]
    rest_payload = { 'compute_attributes' => {}, 'interfaces_attributes' => { '0' => row } }
    rest.attributes = rest_payload

    ui = build_host
    ui.interfaces = [FakeNicRecord.new('nic-1')]
    ui_payload = { 'compute_attributes' => {}, 'interfaces_attributes' => { '0' => row } }
    ui.update(ui_payload)

    assert_equal ui_payload['compute_attributes'], rest_payload['compute_attributes'],
                 'both entry points must hand change-detect the very same rows'
  end

  def test_the_rest_copy_carries_only_physical_rows
    host = build_host
    host.interfaces = [FakeNicRecord.new('nic-1'), FakeNicRecord.new('bmc-1', physical: false)]
    attributes = { 'compute_attributes' => {},
                   'interfaces_attributes' => { '0' => { 'id' => 'nic-1' },
                                                '1' => { 'id' => 'bmc-1', 'type' => 'Nic::BMC' } } }

    host.attributes = attributes

    assert_equal ['0'], attributes['compute_attributes']['interfaces_attributes'].keys,
                 'the physical row rides; the BMC row stays out on the REST path too'
  end

  # The API controller's host_attributes() converts the posted interfaces hash
  # to an ARRAY before assigning, so the REST path always rides the array
  # branch; the rows must land under the SAME string indexes the web form's
  # hash branch produces, or change-detect cannot match them against fog.
  def test_the_rest_array_shape_converges_on_the_ui_hash_shape
    row = { 'id' => 'nic-1', 'compute_attributes' => { 'logical_switch_id' => 'switch-1' } }
    rest = build_host
    rest.interfaces = [FakeNicRecord.new('nic-1')]
    rest_payload = { 'compute_attributes' => {}, 'interfaces_attributes' => [row] }
    rest.attributes = rest_payload

    ui = build_host
    ui.interfaces = [FakeNicRecord.new('nic-1')]
    ui_payload = { 'compute_attributes' => {}, 'interfaces_attributes' => { '0' => row } }
    ui.update(ui_payload)

    assert_equal ui_payload['compute_attributes'], rest_payload['compute_attributes'],
                 'the REST array shape and the UI hash shape must hand change-detect the very same rows'
  end

  def test_a_new_record_leaves_the_create_path_byte_unchanged
    host = build_host
    host.new_record = true
    host.interfaces = [FakeNicRecord.new('nic-1')]
    row = { 'id' => 'nic-1', 'compute_attributes' => { 'logical_switch_id' => 'switch-1' } }
    attributes = { 'compute_attributes' => {}, 'interfaces_attributes' => { '0' => row } }

    host.attributes = attributes

    assert_equal({}, attributes['compute_attributes'],
                 'a new record copies nothing; the create path assigns through assign_attributes')
  end

  def test_non_hyper_v_and_compute_less_payloads_skip_the_rest_copy
    other = build_host(provider: 'Libvirt')
    other.interfaces = [FakeNicRecord.new('nic-1')]
    attributes = { 'compute_attributes' => { 'memory_startup' => 1 },
                   'interfaces_attributes' => { '0' => { 'id' => 'nic-1' } } }
    other.attributes = attributes
    assert_equal({ 'memory_startup' => 1 }, attributes['compute_attributes'],
                 "another provider's payload stays theirs")

    compute_less = build_host
    compute_less.interfaces = [FakeNicRecord.new('nic-1')]
    bare = { 'interfaces_attributes' => { '0' => { 'id' => 'nic-1' } } }
    compute_less.attributes = bare
    assert_nil bare['compute_attributes'], 'no compute side was asked for; none is invented'
  end

  # ---- the copy strips the form-facing STI key (the shared normalization) ----

  # Core's API controller injects the STI discriminator (type) into every
  # id-less row, and the form's row partials emit it for every row; the wire
  # has no -Type parameter and the input gate is strict by design. The shared
  # copy strips the key from the COMPUTE side — the submitted row keeps it for
  # nested-attributes assignment — so both entry points normalize identically.
  def test_the_copy_strips_the_form_facing_sti_key_on_the_rest_path
    host = build_host
    row = { 'type' => 'Nic::Managed',
            'compute_attributes' => { 'vm_network_id' => 'net-1' } }
    attributes = { 'compute_attributes' => {}, 'interfaces_attributes' => [row] }

    host.attributes = attributes

    copied = attributes['compute_attributes']['interfaces_attributes']['0']
    refute copied.key?('type'), 'the compute side must not carry the form-facing STI key'
    assert row.key?('type'), 'the submitted row keeps its type for nested-attributes assignment'
    assert_equal({ 'vm_network_id' => 'net-1' }, copied['compute_attributes'])
  end

  def test_the_ui_path_strips_the_same_key_the_rest_path_strips
    host = build_host
    attributes = { 'compute_attributes' => {},
                   'interfaces_attributes' => { '0' => { 'type' => 'Nic::Managed',
                                                         'compute_attributes' => { 'vm_network_id' => 'net-1' } } } }

    host.update(attributes)

    copied = attributes['compute_attributes']['interfaces_attributes']['0']
    refute copied.key?('type'), 'the shared copy strips on the UI path exactly as on the REST path'
    assert_equal({ 'vm_network_id' => 'net-1' }, copied['compute_attributes'])
  end

  def test_the_strip_keeps_the_logical_switch_keys_the_refusal_reads
    host = build_host
    host.interfaces = [FakeNicRecord.new('nic-1')]
    row = { 'id' => 'nic-1', 'type' => 'Nic::Managed',
            'compute_attributes' => { 'identity' => 'nic-1', 'vm_network_id' => 'net-1',
                                      'logical_switch_id' => 'switch-1' } }
    attributes = { 'compute_attributes' => {}, 'interfaces_attributes' => { '0' => row } }

    host.attributes = attributes

    copied = attributes['compute_attributes']['interfaces_attributes']['0']
    refute copied.key?('type')
    assert_equal({ 'identity' => 'nic-1', 'vm_network_id' => 'net-1', 'logical_switch_id' => 'switch-1' },
                 copied['compute_attributes'],
                 'the nested wire block survives the strip — the LS-edit refusal reads logical_switch_id')
  end

  # The strip drops what the gate does not know; it cannot drop what the gate
  # must judge. An unknown key dies in the strip, but a key the gate knows
  # carrying a value it refuses — a device identifier none of its three shapes
  # matches — rides the strip and still meets the refusal.
  def test_the_strip_does_not_weaken_the_input_gate
    host = build_host
    clean = { 'compute_attributes' => {},
              'interfaces_attributes' => [{ 'type' => 'Nic::Managed',
                                            'compute_attributes' => { 'switch_name' => 'vSwitch0' } }] }
    host.attributes = clean
    ForemanHyperv::InputValidation.validate_hash!(clean['compute_attributes'], context: :vm)

    bogus = { 'compute_attributes' => {},
              'interfaces_attributes' => [{ 'type' => 'Nic::Managed', 'identity' => 'not a device id' }] }
    host.attributes = bogus
    assert_raises(ForemanHyperv::UnsafeIdentifier) do
      ForemanHyperv::InputValidation.validate_hash!(bogus['compute_attributes'], context: :vm)
    end
  end

  # ---- the SCVMM async-create deferral: match + power-on ride the job wait ----

  # The SCVMM create is asynchronous: core reuses the create answer's fog
  # object (carrying the transient job id) from setCompute through
  # setComputeDetails and setComputePowerUp, so the deferral gate sees it at
  # both. While the job runs the machine has no hardware — core's synchronous
  # NIC match and premature power-on must defer; every other shape takes super.
  def build_deferral_host(scvmm:, job_id:, provider: 'Hyper-V')
    host = build_host(provider: provider)
    host.compute_resource.scvmm = scvmm
    host.vm = FakeScvmmServer.new(job_id)
    host
  end

  def test_an_async_scvmm_create_defers_the_nic_match
    host = build_deferral_host(scvmm: true, job_id: 'job-1')

    assert_equal true, host.match_macs_to_nics(:mac)
    refute host.mac_match_ran, "the deferral must keep core's synchronous match from running"
  end

  def test_an_async_scvmm_create_defers_the_power_on
    host = build_deferral_host(scvmm: true, job_id: 'job-1')

    assert_equal true, host.setComputePowerUp
    refute host.power_up_ran, 'the job wait owns the post-create start; core must not race it'
  end

  # The bootdisk create passes start_after: false to the job wait — core's
  # power-on (or BootdiskPull's deferred step after the ISO attaches) owns
  # it. Deferring power-on here as well left the machine off: neither path
  # powered it on.
  def test_a_bootdisk_scvmm_create_defers_the_nic_match_but_not_the_power_on
    host = build_deferral_host(scvmm: true, job_id: 'job-1')
    host.provision_method = 'bootdisk'

    assert_equal true, host.match_macs_to_nics(:mac)
    refute host.mac_match_ran, 'the machine has no hardware until the job completes'
    assert_equal true, host.setComputePowerUp
    assert host.power_up_ran, 'the bootdisk create relies on this path to power the machine on'
  end

  def test_a_synchronous_create_matches_and_powers_up_through_core
    host = build_deferral_host(scvmm: true, job_id: nil)

    assert_equal true, host.match_macs_to_nics(:mac)
    assert host.mac_match_ran
    assert_equal true, host.setComputePowerUp
    assert host.power_up_ran
  end

  def test_direct_mode_defers_nothing
    host = build_deferral_host(scvmm: false, job_id: 'job-1')

    assert_equal true, host.match_macs_to_nics(:mac)
    assert host.mac_match_ran
    assert_equal true, host.setComputePowerUp
    assert host.power_up_ran
  end

  def test_a_non_hyper_v_host_defers_nothing
    host = build_deferral_host(scvmm: true, job_id: 'job-1', provider: 'Libvirt')

    assert_equal true, host.match_macs_to_nics(:mac)
    assert host.mac_match_ran
  end

  # The picker's chosen MACs land on Foreman's NICs while the job still runs —
  # the create's own answer carries them, and the build's TFTP/DHCP/PXE
  # configs must be written with the exact static MACs before any power-on.
  def test_the_chosen_macs_land_on_the_nics_before_the_job_finishes
    host = build_deferral_host(scvmm: true, job_id: 'job-1')
    host.vm.scvmm_planned_macs = [{ index: 0, mac_address: '0016D3CC001A', nic_position: 0 }]
    host.interfaces = [FakeNicRecord.new('nic-1'), FakeNicRecord.new('nic-2', physical: false)]

    assert_equal true, host.match_macs_to_nics(:mac)
    assert_equal '00:16:d3:cc:00:1a', host.interfaces[0].mac
    assert host.interfaces[0].saved?, 'the written NIC saves'
    assert_nil host.interfaces[1].mac, 'the non-physical row is untouched'
    refute host.mac_match_ran, 'the deferral still holds'
  end

  def test_the_chosen_mac_positions_count_the_physical_rows
    host = build_deferral_host(scvmm: true, job_id: 'job-1')
    host.vm.scvmm_planned_macs = [
      { index: 0, mac_address: '00:16:d3:cc:00:1a', nic_position: 1 },
      { index: 1, mac_address: '00:16:d3:cc:00:1b', nic_position: 0 }
    ]
    host.interfaces = [FakeNicRecord.new('a'), FakeNicRecord.new('b', physical: false), FakeNicRecord.new('c')]

    host.match_macs_to_nics(:mac)

    assert_equal '00:16:d3:cc:00:1b', host.interfaces[0].mac
    assert_equal '00:16:d3:cc:00:1a', host.interfaces[2].mac
  end

  def test_a_chosen_mac_the_nic_already_answers_writes_nothing
    host = build_deferral_host(scvmm: true, job_id: 'job-1')
    host.vm.scvmm_planned_macs = [{ index: 0, mac_address: '00:16:d3:cc:00:1a', nic_position: 0 }]
    host.interfaces = [FakeNicRecord.new('nic-1', mac: '00-16-D3-CC-00-1A')]

    host.match_macs_to_nics(:mac)

    refute host.interfaces[0].saved?, 'the same address in another spelling never re-saves'
  end

  def test_a_reloaded_machine_with_no_live_job_id_matches_through_core
    host = build_deferral_host(scvmm: true, job_id: 'job-1')
    host.vm = nil

    assert_equal true, host.match_macs_to_nics(:mac)
    assert host.mac_match_ran
  end
end
