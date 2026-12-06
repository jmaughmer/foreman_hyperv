# frozen_string_literal: true

require 'test_helper'
require 'active_support/test_case'

# the switch the machine form names is a per-node GUID, and a machine
# placed on another node dials it on the wrong host. The form's switch value
# is the id from the compute resource's own network list — a list read from
# the endpoint — and a virtual switch is per-node: the same name on two nodes
# is two switches with two GUIDs (measured twice, §28 and §33.3's E12b:
# Get-VMSwitch -Id with a foreign node's GUID RAISES "No Ethernet switch
# could be found matching the specified criteria" rather than answering
# empty). So a create onto a second cluster node died in fog's NIC switch
# save (create_interfaces sets the endpoint's switch_id on the VM's NIC, the
# save sees a switch change, and the resolve dials Get-VMSwitch -Id on the
# TARGET node), which is exactly what the first clustered machine driven through
# the form hit, in that create's own production-log lines.
#
# The name is the identifier the nodes share: the network list offers only
# switches whose names every node answers (§28's shared-name listing), so
# the plugin translates the endpoint's GUID back to that name and hands fog
# the name — Get-VMSwitch -Name on the target answers for the node's own
# switch of that name. A GUID the endpoint's list does not carry is left
# exactly as it arrived: that switch is missing even from the endpoint, and
# the loud error it earns is the honest answer, not a silent name miss.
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

class HypervSwitchTranslationTest < ActiveSupport::TestCase
  alias assert_not refute

  CR_URL = 'http://node1.lab.example.com:5985/wsman'
  ENDPOINT_SWITCH_GUID = '908ed04b-1960-48b2-9cab-037e9cebf603'
  FOREIGN_SWITCH_GUID = '05a9ea44-0000-4000-8000-000000000000'

  FakeSwitch = Struct.new(:name, :id)

  # Records exactly which writer the interface hash reached: the bug is the
  # switch_id GUID surviving into the NIC, so the assertion has to be about
  # what the NIC was assigned, not about what fog eventually sent.
  class FakeNic
    attr_accessor :switch_id, :switch_name, :vlan_operation_mode, :mac, :identity, :is_legacy
    attr_reader :saved

    def initialize
      @saved = false
    end

    # The fog rows these fakes stand in for: the pre-created NIC comes back
    # persisted, and synthetic is its shape unless a caller asks for legacy.
    def persisted?
      true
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
    # The update path decides the legacy shape on the machine's power state.
    vm.stubs(:state).returns(:Off)
    vm
  end

  test 'a create connects by the switch name the nodes share, not by the endpoint GUID' do
    cr = build_cr
    nic = FakeNic.new
    vm = build_vm(nic)
    attrs = {
      interfaces_attributes: {
        '0' => { switch_id: ENDPOINT_SWITCH_GUID, vlan_operation_mode: 'Untagged' }
      }
    }

    cr.send(:create_interfaces, vm, attrs)

    assert_equal 'External', nic.switch_name
    assert_nil nic.switch_id
    assert nic.saved
  end

  test 'a GUID the endpoint never reported is passed through untouched' do
    cr = build_cr
    nic = FakeNic.new
    vm = build_vm(nic)
    attrs = {
      interfaces_attributes: {
        '0' => { switch_id: FOREIGN_SWITCH_GUID, vlan_operation_mode: 'Untagged' }
      }
    }

    cr.send(:create_interfaces, vm, attrs)

    assert_equal FOREIGN_SWITCH_GUID, nic.switch_id
    assert_nil nic.switch_name
  end

  test 'an edit resolves the endpoint GUID to the shared name the same way' do
    cr = build_cr
    nic = FakeNic.new
    vm = build_vm(nic)
    attrs = {
      interfaces_attributes: {
        '0' => { compute_attributes: { switch_id: ENDPOINT_SWITCH_GUID, vlan_operation_mode: 'Untagged' } }
      }
    }

    cr.send(:update_interfaces, vm, attrs)

    assert_equal 'External', nic.switch_name
    assert_nil nic.switch_id
    assert nic.saved
  end

  # The rows the form posts: an existing mapped NIC reads from one listing
  # read instead of one Get-VMNetworkAdapter per NIC, and a row that only
  # carries a Foreman id — never identity-mapped — is the sync's to map, not
  # the adapter's to create.
  test 'three existing NICs cost one adapter read, not three' do
    cr = build_cr
    adapters = (0..2).map do |i|
      nic = FakeNic.new
      nic.stubs(:id).returns("adapter-#{i}")
      nic
    end
    nics = mock('network adapters')
    nics.expects(:all).once.returns(adapters)
    nics.expects(:get).never
    vm = mock('vm')
    vm.stubs(:network_adapters).returns(nics)
    vm.stubs(:state).returns(:Off)
    attrs = {
      interfaces_attributes: {
        '0' => { compute_attributes: { identity: 'adapter-0', switch_id: ENDPOINT_SWITCH_GUID } },
        '1' => { compute_attributes: { identity: 'adapter-1' } },
        '2' => { compute_attributes: { identity: 'adapter-2' } }
      }
    }

    cr.send(:update_interfaces, vm, attrs)

    assert adapters.all?(&:saved), 'every identity row was written from the one read'
  end

  test 'an edit with only new NICs pays no adapter read' do
    cr = build_cr
    nic = FakeNic.new
    nics = mock('network adapters')
    nics.expects(:all).never
    nics.expects(:new).once.returns(nic)
    vm = mock('vm')
    vm.stubs(:network_adapters).returns(nics)
    vm.stubs(:state).returns(:Off)
    attrs = {
      interfaces_attributes: {
        '0' => { compute_attributes: { switch_id: ENDPOINT_SWITCH_GUID } }
      }
    }

    cr.send(:update_interfaces, vm, attrs)

    assert nic.saved, 'a brand-new row still grows its adapter'
  end

  test 'an identity the listing does not carry falls back to the per-NIC get' do
    cr = build_cr
    nics = mock('network adapters')
    nics.stubs(:all).returns([])
    nics.expects(:get).with('ghost-adapter').raises(Fog::Errors::NotFound, 'gone')
    vm = mock('vm')
    vm.stubs(:network_adapters).returns(nics)
    vm.stubs(:state).returns(:Off)
    attrs = {
      interfaces_attributes: {
        '0' => { compute_attributes: { identity: 'ghost-adapter' } }
      }
    }

    assert_raises(Fog::Errors::NotFound) { cr.send(:update_interfaces, vm, attrs) }
  end

  test 'an existing row without an identity grows no adapter' do
    cr = build_cr
    nic = FakeNic.new
    vm = build_vm(nic)
    attrs = {
      interfaces_attributes: {
        '0' => { id: 'nic-record-1', compute_attributes: { switch_id: ENDPOINT_SWITCH_GUID } }
      }
    }

    cr.send(:update_interfaces, vm, attrs)

    assert_not nic.saved, 'the row is the sync\'s to map; the edit must not grow an adapter for it'
  end
end
