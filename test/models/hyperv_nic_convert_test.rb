# frozen_string_literal: true

require 'test_helper'
require 'active_support/test_case'

# The generation 1 machine New-VM leaves behind carries one auto-created LEGACY
# network adapter, and the driver that drives it (the tulip family) was removed
# from the enterprise Linux installer set. A machine whose media boots fine
# therefore reaches anaconda with NO usable NIC: zero DHCP frames on the wire,
# no kickstart fetch, no built callback — measured directly on a DVD-booted
# acceptance ride whose guest sat silent for 41 minutes while the DVD, boot
# order, media bytes, and shaping all proved correct.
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

  CR_URL = 'http://node1.lab.example.com:5985/wsman'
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
      name: 'lab-hyperv',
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
    { interfaces_attributes: { '0' => { switch_id: ENDPOINT_SWITCH_GUID }.merge(extra) } }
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
end
