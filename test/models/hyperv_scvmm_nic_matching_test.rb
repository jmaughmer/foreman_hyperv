# frozen_string_literal: true

# The SCVMM NIC matching (ADR 0003 §7 decision 17): the sync's narrowing
# answers from the facts the channel carries. The display summary's NIC rows
# natively carry the VM network + the VLAN (vlan_enabled/vlan_id) — the
# match's facts ride the rows in hand, so the direct rung's separate
# narrowing reads (fog's vlan_setting family — the host-side
# Get-VMNetworkAdapterVlan compound, no SCVMM counterpart) never run on the
# SCVMM path: the addressing boundary stays un-crossed (evidence 37 §7a's
# measured refusal). The operation-mode vocabulary (Untagged/Access/Trunk/
# Private) is a direct-mode shape — the SCVMM adapter surface carries no
# modes and the SCVMM NIC write surface accepts none; the ask's SCVMM VLAN
# fact is the manual VLAN id, and a blank ask is the gate's own "no VLAN
# intent" vocabulary. The wire double records every service call: a recorded
# call beyond scvmm? is a wire trip the narrowing was meant to avoid.
require 'test_helper'

class HypervScvmmNicMatchingTest < ActiveSupport::TestCase
  alias assert_not refute

  VM_GUID = '3f2a1b4c-5d6e-4f70-8a9b-0c1d2e3f4a5b'
  NETWORK_ID = 'a7c4e8f2-1b3d-4c5e-9f0a-2b4d6e8f0a1c'
  OTHER_NETWORK_ID = 'b8d5f9a3-2c4e-4d6f-8a1b-3c5e7f9a0b2d'
  ADAPTER_ID = '84B39840-3455-4A56-A585-D84556520B89'

  # The service double that records every call (the ScvmmWireDouble idiom of
  # hyperv_scvmm_attributes_test): the SCVMM narrowing answers scvmm? and
  # nothing else, so a recorded call beyond it is a wire trip. The chain
  # recorder absorbs a follow-on call so a trip records instead of crashing
  # the assertion it proves.
  class NicWireDouble
    attr_reader :calls

    def initialize(scvmm:)
      @scvmm = scvmm
      @calls = []
    end

    def scvmm?
      @calls << :scvmm?
      @scvmm
    end

    def method_missing(name, *)
      @calls << name
      NicTripRecorder.new(@calls, name)
    end

    def respond_to_missing?(*)
      true
    end
  end

  class NicTripRecorder
    def initialize(calls, name)
      @calls = calls
      @name = name
    end

    def method_missing(name, *)
      @calls << :"#{@name}.#{name}"
      nil
    end

    def respond_to_missing?(*)
      true
    end
  end

  # The Foreman NIC as core hands select_nic mid-orchestration: the battery's
  # [8/13] no-LS ADD shape — the VM network, nothing else (no MAC yet: the
  # match delivers it; no identity: that is what the match must set).
  NicDouble = Struct.new(:mac, :compute_attributes, keyword_init: true)

  def setup
    @service = NicWireDouble.new(scvmm: true)
  end

  def server
    Fog::Hyperv::Compute::Server.new(service: @service, id: VM_GUID, name: 'vm-1')
  end

  # An adapter exactly as the display summary's row answers it: the carried
  # fabric facts, no switch facts (the SCVMM channel carries none).
  def adapter(attrs = {})
    Fog::Hyperv::Compute::NetworkAdapter.new(
      { service: @service, id: ADAPTER_ID, vm_id: VM_GUID,
        mac_address: '00:15:5D:01:42:10' }.merge(attrs)
    )
  end

  # ---- the probe's shape: the no-LS add ----

  def test_the_no_switch_add_matches_from_the_carried_rows_without_a_wire
    nic = NicDouble.new(mac: nil, compute_attributes: { 'vm_network_id' => NETWORK_ID })
    rows = [adapter(vm_network_id: NETWORK_ID, vlan_enabled: false, vlan_id: nil)]

    matched = server.select_nic(rows, nic)

    assert_equal ADAPTER_ID, matched&.id
    assert_equal ADAPTER_ID, nic.compute_attributes['identity'],
                 'the match sets the identity the sync stores'
    assert_equal [:scvmm?], @service.calls,
                 'the SCVMM narrowing dialed no read — the carried rows answer it'
  end

  # ---- the rungs: only what the ask states ----

  def test_the_network_rung_excludes_a_different_network
    nic = NicDouble.new(mac: nil, compute_attributes: { 'vm_network_id' => NETWORK_ID })
    rows = [adapter(vm_network_id: OTHER_NETWORK_ID, vlan_enabled: false, vlan_id: nil)]

    assert_nil server.select_nic(rows, nic),
               'an ask naming another network names no adapter — the rung refuses the guess'
    assert_equal [:scvmm?], @service.calls
  end

  def test_the_network_id_compares_the_fabric_way
    nic = NicDouble.new(mac: nil, compute_attributes: { 'vm_network_id' => NETWORK_ID.upcase })
    rows = [adapter(vm_network_id: NETWORK_ID, vlan_enabled: false, vlan_id: nil)]

    assert_equal ADAPTER_ID, server.select_nic(rows, nic)&.id,
                 'the fabric compares ids case-insensitively'
  end

  def test_the_vlan_rung_narrows_on_the_carried_vlan_id
    nic = NicDouble.new(mac: nil, compute_attributes: { 'vm_network_id' => NETWORK_ID, 'vlan_id' => '42' })
    plain = adapter(vm_network_id: NETWORK_ID, vlan_enabled: false, vlan_id: nil)
    vlaned = adapter(id: 'C2D4E6F8-0A1C-4E2A-8B3D-5F7A9C1E3B5D',
                     vm_network_id: NETWORK_ID, vlan_enabled: true, vlan_id: 42)

    matched = server.select_nic([plain, vlaned], nic)

    assert_equal 'C2D4E6F8-0A1C-4E2A-8B3D-5F7A9C1E3B5D', matched&.id,
                 'the manual VLAN ask narrows to the adapter carrying it'
    assert_equal [:scvmm?], @service.calls
  end

  def test_a_blank_vlan_ask_narrows_nothing_it_is_the_gates_no_vlan_intent
    nic = NicDouble.new(mac: nil, compute_attributes: { 'vm_network_id' => NETWORK_ID })
    # The subnet-carried-VLAN adapter first: a blank ask must not exclude it.
    vlaned = adapter(vm_network_id: NETWORK_ID, vlan_enabled: true, vlan_id: 7)
    plain = adapter(id: 'D3E5F7A9-1B2D-4F3C-9C4E-6A8B0D2F4C6E',
                    vm_network_id: NETWORK_ID, vlan_enabled: false, vlan_id: nil)

    matched = server.select_nic([vlaned, plain], nic)

    assert_equal ADAPTER_ID, matched&.id,
                 'a blank VLAN ask names no VLAN fact — it narrows nothing, never demands untagged'
    assert_equal [:scvmm?], @service.calls
  end

  # ---- the single-adapter shortcut still precedes the rung ----

  def test_a_bare_ask_on_a_single_adapter_still_matches_it
    nic = NicDouble.new(mac: nil, compute_attributes: {})
    rows = [adapter(vm_network_id: NETWORK_ID, vlan_enabled: false, vlan_id: nil)]

    assert_equal ADAPTER_ID, server.select_nic(rows, nic)&.id
    assert_empty @service.calls,
                 'the single-adapter shortcut precedes the rung — no mode question reaches the service'
  end
end
