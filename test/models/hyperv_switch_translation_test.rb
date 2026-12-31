# frozen_string_literal: true

require 'test_helper'
require 'active_support/test_case'

# the switch the machine form names is a per-node GUID, and a machine
# placed on another node dials it on the wrong host. The form's switch value
# is the id from the compute resource's own network list — a list read from
# the endpoint — and a virtual switch is per-node: the same name on two nodes
# is two switches with two GUIDs (Get-VMSwitch -Id with a foreign node's
# GUID RAISES "No Ethernet switch
# could be found matching the specified criteria" rather than answering
# empty). So a create onto a second cluster node died in fog's NIC switch
# save (the create path set the endpoint's switch_id on the VM's NIC, the
# save saw a switch change, and the resolve dialed Get-VMSwitch -Id on the
# TARGET node), which is exactly what the first clustered machine driven through
# the form hit, in that create's own production-log lines.
#
# The name is the identifier the nodes share: the network list offers only
# switches whose names every node answers (the shared-name listing), so the
# plugin translates the endpoint's GUID back to that name and hands fog the
# name — Get-VMSwitch -Name on the target answers for the node's own
# switch of that name. The compound create's vocabulary carries the switch
# by that NAME and never by a GUID, so a GUID no listing answers has no
# honest name to ride: the create REFUSES before any wire — a row that
# quietly dropped the switch would attach the node's default switch, and the
# silent miss is the failure, not the answer.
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

  CR_URL = 'http://node1.example.com:5985/wsman'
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
      name: 'test-cr',
      url: CR_URL,
      user: 'admin@lab.example.com',
      password: 'password'
    )
    cr.stubs(:client)
    cr.stubs(:switches).returns([FakeSwitch.new('External', ENDPOINT_SWITCH_GUID)])
    cr.stubs(:preassign_static_macs).returns(['00155D1FD201'])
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
    vm.stubs(:name).returns('web01')
    vm
  end

  # The compound create's adapter rows: the translation rides the one script's
  # Add — the GUID the form stored becomes the name every node answers, and
  # the GUID itself never rides.
  def compound_rows(cr, attrs)
    interfaces = cr.send(:compound_interface_rows, attrs)
    cr.send(:compound_adapter_rows, interfaces, Array.new(interfaces.size), cr.client)
  end

  test 'a create connects by the switch name the nodes share, not by the endpoint GUID' do
    cr = build_cr
    attrs = {
      interfaces_attributes: {
        '0' => { switch_id: ENDPOINT_SWITCH_GUID, vlan_operation_mode: 'Untagged' }
      }
    }

    rows = compound_rows(cr, attrs)

    assert_equal 'External', rows.first[:switch_name]
    refute rows.first.key?(:switch_id),
           'the endpoint GUID does not ride: the shared name the Add dials replaces it'
  end

  test 'a GUID the endpoint never reported is refused before the compound' do
    cr = build_cr
    attrs = {
      interfaces_attributes: {
        '0' => { switch_id: FOREIGN_SWITCH_GUID, vlan_operation_mode: 'Untagged' }
      }
    }

    error = assert_raises(ForemanHyperv::OperationRefused) { compound_rows(cr, attrs) }

    assert_includes error.message, FOREIGN_SWITCH_GUID, 'the refusal names the switch nothing answers'
    assert_includes error.message, 'nothing was created',
                    'the refusal lands before the compound: a silent default-switch attach ' \
                    'is the miss, not the answer'
  end

  # The routed create: the machine lands on another node, so the compound's
  # switch read would ride THAT node — but the row's GUID is the endpoint's
  # (the form's listing is the endpoint's), and the target answers the same
  # name with its OWN guid. The endpoint's listing is the translation source;
  # the shared name is what rides.
  test 'a routed create carries the shared name, translating the endpoint GUID through the endpoint listing' do
    cr = ForemanHyperv::Hyperv.new(name: 'routed-cr', url: CR_URL,
                                   user: 'admin@lab.example.com', password: 'password')
    target = mock('target node host')
    cr.stubs(:endpoint_switch_list).returns([{ id: ENDPOINT_SWITCH_GUID, name: 'External' }])
    cr.stubs(:switches).returns([FakeSwitch.new('External', FOREIGN_SWITCH_GUID)])
    cr.stubs(:client).returns(mock('endpoint client'))
    node_client = mock('node client')
    node_hosts = mock('node hosts')
    node_hosts.stubs(:first).returns(target)
    node_client.stubs(:hosts).returns(node_hosts)

    attrs = {
      interfaces_attributes: {
        '0' => { switch_id: ENDPOINT_SWITCH_GUID, vlan_operation_mode: 'Untagged' }
      }
    }
    interfaces = cr.send(:compound_interface_rows, attrs)

    rows = cr.send(:compound_adapter_rows, interfaces, Array.new(interfaces.size), node_client)

    assert_equal 'External', rows.first[:switch_name],
                 'the endpoint GUID the form stored translates to the name the target answers ' \
                 'by name — the endpoint listing is the source, never the target node GUID'
    refute rows.first.key?(:switch_id), 'the GUID does not ride: the shared name replaces it'
  end

  # The fallback arm of the resolution order: the endpoint listing answers
  # nothing for the row GUID (a silent endpoint, or a row built against the
  # node itself — an API client can name a switch no endpoint listing knows),
  # and the row carries the target node's own GUID. That node's listing is the
  # one table that knows it, so it answers.
  test 'a row carrying a GUID only the target listing answers resolves through it' do
    cr = ForemanHyperv::Hyperv.new(name: 'target-guid-cr', url: CR_URL,
                                   user: 'admin@lab.example.com', password: 'password')
    target = mock('target node host')
    cr.stubs(:endpoint_switch_list).returns([])
    cr.stubs(:switches).returns([FakeSwitch.new('External', FOREIGN_SWITCH_GUID)])
    cr.stubs(:client).returns(mock('endpoint client'))
    node_client = mock('node client')
    node_hosts = mock('node hosts')
    node_hosts.stubs(:first).returns(target)
    node_client.stubs(:hosts).returns(node_hosts)

    attrs = {
      interfaces_attributes: {
        '0' => { switch_id: FOREIGN_SWITCH_GUID, vlan_operation_mode: 'Untagged' }
      }
    }
    interfaces = cr.send(:compound_interface_rows, attrs)

    rows = cr.send(:compound_adapter_rows, interfaces, Array.new(interfaces.size), node_client)

    assert_equal 'External', rows.first[:switch_name],
                 'the node listing answers the row GUID it knows — the silent endpoint does not strand it'
    refute rows.first.key?(:switch_id), 'the GUID does not ride: the shared name replaces it'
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
    vm.stubs(:name).returns('web01')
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
