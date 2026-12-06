# frozen_string_literal: true

require 'test_helper'
require 'active_support/test_case'

# The generation 1 machine New-VM leaves behind carries one auto-created LEGACY
# network adapter, and the driver that drives it (the tulip family) was removed
# from the enterprise Linux installer set. A machine whose media boots fine
# therefore reaches anaconda with NO usable NIC: zero DHCP frames on the wire,
# no kickstart fetch, no built callback — a DVD-booted acceptance ride
# proved it: the guest sat silent while the DVD, boot order, media bytes,
# and shaping all proved correct.
#
# The create path's contract is INTENT: unless the interface explicitly asks
# for a legacy adapter, create_interfaces asks the pre-created NIC to become
# synthetic (is_legacy = false), and the fog model's save composes the convert
# compound, retires the dead adapter identity, and lands every remaining write
# on the adapter the compound answered — the contract doc pins that split, and
# fog's own suite pins the mechanism. What this file pins is the plugin side:
# the intent set before the save, and never a merge of fog identities across
# the repo boundary (fog-core keeps merge_attributes protected — a caller that
# reaches for it dies with NoMethodError, which an acceptance ride proved).
# The edit half is pinned too, through the public save_vm: a spoken legacy
# intent moves the shape only when the machine and the adapter allow it, and
# silence about the shape (absent, nil, blank) never moves it.
ENV['RAILS_ENV'] = 'test'
unless defined?(FOREMAN_BOOT)
  FOREMAN_BOOT = [
    File.expand_path('../../config/environment.rb', __dir__),
    File.expand_path('../../../config/environment.rb', __dir__),
    File.expand_path('../../../../config/environment.rb', __dir__)
  ].find { |path| File.exist?(path) }
end
require FOREMAN_BOOT if FOREMAN_BOOT && !(defined?(Rails) && Rails.application)

require 'fog/hyperv' if FOREMAN_BOOT || (defined?(Rails) && Rails.application)

class HypervNicConvertTest < ActiveSupport::TestCase
  alias assert_not refute

  CR_URL = 'http://node1.example.com:5985/wsman'
  ENDPOINT_SWITCH_GUID = '908ed04b-1960-48b2-9cab-037e9cebf603'
  VM_ID = '1c51c4ee-df90-4cee-a9f7-218888711248'
  OLD_NIC_ID = '7f2b2a3d-0d5c-4b52-8f0a-3b41e1e1f9e2'

  FakeSwitch = Struct.new(:name, :id)

  # The fog adapter as the create path finds it: a persisted row loaded from
  # the node, or a fresh object for the extra-interface case.
  class FakeNic
    ATTRS = %i[switch_id switch_name vlan_operation_mode mac_address is_legacy id].freeze

    attr_accessor(*ATTRS)
    attr_reader :saved

    def initialize(is_legacy:, persisted: true, id: OLD_NIC_ID)
      @is_legacy = is_legacy
      @persisted = persisted
      @id = id
      @saved = false
    end

    def persisted?
      @persisted
    end

    def save
      @saved = true
    end
  end

  def build_cr
    cr = ForemanHyperv::Hyperv.new(
      name: 'test-cr',
      url: CR_URL,
      user: 'admin@lab.example.com',
      password: 'password'
    )
    cr.stubs(:client)
    cr.stubs(:switches).returns([FakeSwitch.new('External', ENDPOINT_SWITCH_GUID)])
    cr
  end

  def build_vm(nic)
    nics = mock('network adapters')
    nics.stubs(:first).returns(nic)
    nics.stubs(:new).returns(nic)
    nics.stubs(:all).returns([])
    vm = mock('vm')
    vm.stubs(:network_adapters).returns(nics)
    vm.stubs(:id).returns(VM_ID)
    vm.stubs(:computer_name).returns('node2.lab.example.com')
    vm
  end

  def iface_attrs(extra = {})
    # The conversion contract: the pre-created NIC reshapes only for media that
    # must see the network, so the create attrs carry the boot disk method.
    {
      provision_method: 'bootdisk',
      interfaces_attributes: { '0' => { switch_id: ENDPOINT_SWITCH_GUID }.merge(extra) }
    }
  end

  test 'the pre-created legacy NIC is asked to become synthetic before the save' do
    cr = build_cr
    nic = FakeNic.new(is_legacy: true)

    cr.send(:create_interfaces, build_vm(nic), iface_attrs)

    assert_equal false, nic.is_legacy,
                 'the intent must be set BEFORE the save: fog converts on this change'
    assert_equal 'External', nic.switch_name, 'the interface still gets its switch translation'
    assert nic.saved, 'the save is what carries the intent into the fog compound'
  end

  test 'an interface that explicitly asks for legacy is not asked to convert' do
    cr = build_cr
    nic = FakeNic.new(is_legacy: true)

    cr.send(:create_interfaces, build_vm(nic), iface_attrs(is_legacy: '1'))

    assert_equal true, nic.is_legacy, 'the explicitly legacy pre-created NIC keeps its shape'
    assert_equal 'External', nic.switch_name
    assert nic.saved
  end

  test 'a pre-created NIC that is already synthetic is never touched on the shape' do
    cr = build_cr
    nic = FakeNic.new(is_legacy: false)

    cr.send(:create_interfaces, build_vm(nic), iface_attrs)

    assert_equal false, nic.is_legacy
    assert_equal 'External', nic.switch_name
    assert nic.saved
  end

  test 'a freshly built (not pre-created) adapter carries its explicit legacy request to fog' do
    cr = build_cr
    nic = FakeNic.new(is_legacy: nil, persisted: false, id: nil)

    cr.send(:create_interfaces, build_vm(nic), iface_attrs(is_legacy: '1'))

    assert_equal true, nic.is_legacy,
                 'a new adapter is created legacy — the boolean, not the form string, rides the Add'
    assert nic.saved
  end

  test 'the legacy intent is a boolean, never the form string' do
    cr = build_cr
    nic = FakeNic.new(is_legacy: true)

    cr.send(:create_interfaces, build_vm(nic), iface_attrs(is_legacy: '0'))

    assert_equal false, nic.is_legacy,
                 'an explicit "0" from a form means synthetic in fog terms: false, not "0"'
    assert nic.saved
  end

  # ---- the edit path: public save_vm over every legacy-shape intent ----------
  #
  # The edit contract reads the intent BEFORE writing anything: Hyper-V cannot
  # turn a live machine's legacy adapter into a synthetic one, cannot turn a
  # built synthetic adapter back, and cannot carry a legacy adapter on a
  # generation 2 machine at all. An answer that never spoke about the shape
  # (key absent, nil, blank) is not an intent and must not move the shape.

  NIC_ID = '44a2b1c0-1111-4222-3333-444455556666'

  # An adapter for the edit path: records writes and the save in order.
  class EditNic < FakeNic
    attr_accessor :identity, :switch_name, :switch_id, :network_label, :management_os
    attr_reader :writes, :mac

    def initialize(is_legacy:, persisted: true, id: NIC_ID)
      super
      @writes = []
      @destroyed = false
      @identity = nil
      @mac = nil
      @switch_name = nil
      @switch_id = nil
      @network_label = nil
      @management_os = nil
    end
    # mac= and is_legacy= stay method_missing so the record keeps their writes.

    def destroyed?
      @destroyed
    end

    def destroy
      @destroyed = true
    end

    def method_missing(name, value = nil)
      if name.to_s.end_with?('=')
        @writes << [name.to_s.delete('=').to_sym, value]
        instance_variable_set("@#{name.to_s.delete('=')}", value)
      else
        super
      end
    end

    def respond_to_missing?(name, include_private = false)
      name.to_s.end_with?('=') || super
    end

    def save
      @saved = true
      @writes << :save
    end

    def written?(key)
      @writes.any? { |entry| entry.is_a?(Array) && entry.first == key }
    end
  end

  class EditAdapters
    def initialize(*nics)
      @nics = nics
    end

    # fog's adapter collection answers .all; the edit path reads every
    # identity the edit carries in one pass instead of one get per NIC.
    def all
      @nics
    end

    def get(id)
      @nics.find { |nic| nic.id == id }
    end

    def new(_attributes = nil)
      @built = EditNic.new(is_legacy: nil, persisted: false, id: nil)
    end

    attr_reader :built
  end

  # The machine an edit acts on: fog's state symbols, its generation, and its
  # adapters collection; save_vm reads its attribute map for the merge.
  class EditVm
    attr_reader :network_adapters, :state, :generation

    def initialize(nic, state: :Off, generation: :BIOS)
      @network_adapters = EditAdapters.new(nic)
      @state = state
      @generation = generation
      @dirty = false
      @saved = false
    end

    def attributes
      { memory_startup: 1_073_741_824, memory_minimum: 536_870_912, memory_maximum: 2_147_483_648,
        processor_count: 1, dynamic_memory_enabled: false, notes: '', generation: generation }
    end

    # save_vm writes machine-level intents through these and then asks
    # dirty? whether a vm.save is owed — the fake tracks exactly that.
    attr_reader :saved, :dynamic_memory_enabled

    def memory_startup=(value)
      @memory_startup = value
      @dirty = true
    end

    def processor_count=(value)
      @processor_count = value
      @dirty = true
    end

    def notes=(value)
      @notes = value
      @dirty = true
    end

    def dynamic_memory_enabled=(value)
      @dynamic_memory_enabled = value
      @dirty = true
    end

    def memory_minimum=(value)
      @memory_minimum = value
      @dirty = true
    end

    def memory_maximum=(value)
      @memory_maximum = value
      @dirty = true
    end

    def secure_boot_enabled=(value)
      @secure_boot_enabled = value
      @dirty = true
    end

    def dirty?
      @dirty
    end

    def save
      @saved = true
    end
  end

  def edit_cr(nic, state: :Off, generation: :BIOS)
    cr = build_cr
    vm = EditVm.new(nic, state: state, generation: generation)
    cr.stubs(:find_vm_for_change).returns(vm)
    cr.stubs(:validate_placement!)
    cr.stubs(:update_volumes)
    [cr, vm]
  end

  def edit_attrs(compute, extra = {})
    { '0' => { compute_attributes: compute }.merge(extra) }
  end

  test 'an edit that destroys an identified adapter destroys exactly that adapter' do
    nic = EditNic.new(is_legacy: true)
    cr, _vm = edit_cr(nic)

    cr.save_vm(VM_ID, interfaces_attributes: edit_attrs({ identity: NIC_ID }, _destroy: '1'))

    assert nic.destroyed?, 'the identified adapter is the one removed'
    refute nic.saved, 'a destroyed adapter carries no writes'
  end

  test 'an edit that destroys an unidentified adapter builds nothing to destroy' do
    nic = EditNic.new(is_legacy: true)
    cr, vm = edit_cr(nic)

    cr.save_vm(VM_ID, interfaces_attributes: edit_attrs({}, _destroy: '1'))

    assert_nil vm.network_adapters.built,
               'an interface row with no identity names no new adapter to build'
    refute nic.destroyed?, 'a row that names no adapter destroys nothing either'
    refute nic.saved
  end

  test 'a persisted legacy adapter takes every spoken synthetic intent while the machine is off' do
    [false, '0'].each do |intent|
      nic = EditNic.new(is_legacy: true)
      cr, _vm = edit_cr(nic)

      cr.save_vm(VM_ID, interfaces_attributes: edit_attrs({ identity: NIC_ID, is_legacy: intent }))

      assert_equal false, nic.is_legacy, "#{intent.inspect} is a spoken synthetic intent"
      assert nic.saved, 'the conversion intent rides the save: fog composes the convert from it'
    end
  end

  test 'a persisted legacy adapter keeps its shape for every spoken legacy intent' do
    [true, '1'].each do |intent|
      nic = EditNic.new(is_legacy: true)
      cr, _vm = edit_cr(nic)

      cr.save_vm(VM_ID, interfaces_attributes: edit_attrs({ identity: NIC_ID, is_legacy: intent }))

      assert_equal true, nic.is_legacy, "#{intent.inspect} is a spoken legacy intent"
      assert nic.saved
    end
  end

  test 'an answer that never spoke about the shape leaves the shape untouched' do
    [nil, '   '].each do |intent|
      nic = EditNic.new(is_legacy: true)
      cr, _vm = edit_cr(nic)

      cr.save_vm(VM_ID, interfaces_attributes: edit_attrs({ identity: NIC_ID, is_legacy: intent }))

      refute nic.written?(:is_legacy),
             "a blank #{intent.inspect} is silence about the shape, not a request to convert"
      assert_equal true, nic.is_legacy
      assert nic.saved, 'the other writes still ride the save'
    end
  end

  test 'converting a legacy adapter on a running machine refuses before any write' do
    [false, '0'].each do |intent|
      nic = EditNic.new(is_legacy: true)
      cr, _vm = edit_cr(nic, state: :Running)

      error = assert_raises(ForemanHyperv::OperationRefused) do
        cr.save_vm(VM_ID, interfaces_attributes: edit_attrs({ identity: NIC_ID, is_legacy: intent }))
      end

      assert_includes error.message, 'needs the virtual machine to be off'
      refute nic.written?(:is_legacy)
      refute nic.saved
    end
  end

  test 'a spoken legacy intent on a running machine is no conversion and passes' do
    nic = EditNic.new(is_legacy: true)
    cr, _vm = edit_cr(nic, state: :Running)

    cr.save_vm(VM_ID, interfaces_attributes: edit_attrs({ identity: NIC_ID, is_legacy: true }))

    assert_equal true, nic.is_legacy
    assert nic.saved
  end

  test 'turning a built synthetic adapter into a legacy one refuses whatever the power state' do
    [true, '1'].each do |intent|
      %i[Off Running].each do |state|
        nic = EditNic.new(is_legacy: false)
        cr, _vm = edit_cr(nic, state: state)

        error = assert_raises(ForemanHyperv::OperationRefused) do
          cr.save_vm(VM_ID, interfaces_attributes: edit_attrs({ identity: NIC_ID, is_legacy: intent }))
        end

        assert_includes error.message, 'is not supported'
        refute nic.written?(:is_legacy), 'the refusal happens before the shape is written'
        refute nic.saved
      end
    end
  end

  test 'a synthetic intent on a synthetic adapter changes nothing and saves nothing of the shape' do
    nic = EditNic.new(is_legacy: false)
    cr, _vm = edit_cr(nic)

    cr.save_vm(VM_ID, interfaces_attributes: edit_attrs({ identity: NIC_ID, is_legacy: false,
                                                          name: 'kept' }))

    assert_equal false, nic.is_legacy, 'fog only composes a convert when the shape actually changes'
    refute_includes nic.writes, [:is_legacy=, true]
    assert_includes nic.writes, [:name, 'kept'], 'the named writes still land'
    assert nic.saved
  end

  test 'a new adapter on a generation 2 machine refuses the legacy intent at validation' do
    nic = EditNic.new(is_legacy: true)
    cr, _vm = edit_cr(nic, generation: :UEFI)
    ForemanHyperv::Hyperv.any_instance.expects(:update_interfaces).never

    error = assert_raises(Foreman::Exception) do
      cr.save_vm(VM_ID, interfaces_attributes: edit_attrs({ is_legacy: true }))
    end

    assert_includes error.message, 'generation 2 virtual machine cannot carry a legacy network adapter'
  end

  test 'the same silence on a generation 2 machine passes validation' do
    nic = EditNic.new(is_legacy: true)
    cr, _vm = edit_cr(nic, generation: :UEFI)

    cr.save_vm(VM_ID, interfaces_attributes: edit_attrs({ identity: NIC_ID, is_legacy: '' }))

    assert_equal true, nic.is_legacy
  end
end
