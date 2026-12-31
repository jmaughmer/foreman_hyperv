# frozen_string_literal: true

require 'test_helper'

# The checkpoint surface's dispatch: the list rides the machine's OWN service
# on the direct side (computer_name routes to the node hosting it) and the
# endpoint client on the SCVMM side; the removal validates both identifiers as
# GUIDs before any wire and acts on the real machine, never a stand-in. The
# zero-call gate for a checkpoint-less machine lives in the display read (the
# count) and the show view — this suite pins the calls the card makes once it
# decides to make them.
class HypervVMCheckpointsTest < ActiveSupport::TestCase
  VM_ID = '94f8b7b0-2a1d-4a1d-9f2e-6c0f1d2e3a4b'
  SCVMM_ID = 'aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee'
  CP_ID = '11111111-2222-3333-4444-555555555555'
  NODE = 'NODE2'
  CR_URL = 'http://node1.example.com:5985/wsman'

  # The machine's own service answers the checkpoint reads, counted.
  class ServiceDouble
    attr_reader :calls

    def initialize
      @calls = []
    end

    def get_vm_checkpoints(**kwargs)
      @calls << [:get_vm_checkpoints, kwargs]
      [{ id: CP_ID, name: 'before-upgrade', creation_time: '2026-01-01T00:00:00.0000000Z' }]
    end

    def new_vm_checkpoint(**kwargs)
      @calls << [:new_vm_checkpoint, kwargs]
      { id: CP_ID, name: kwargs[:name] || 'auto' }
    end

    def restore_vm_checkpoint(**kwargs)
      @calls << [:restore_vm_checkpoint, kwargs]
      true
    end

    def remove_vm_checkpoint(**kwargs)
      @calls << [:remove_vm_checkpoint, kwargs]
      { removed: true }
    end
  end

  # The endpoint client answers the SCVMM pair, counted.
  class ClientDouble
    attr_reader :calls

    def initialize
      @calls = []
    end

    def get_scvmm_vm_checkpoints(**kwargs)
      @calls << [:get_scvmm_vm_checkpoints, kwargs]
      [{ id: CP_ID, name: 'before-upgrade', added_time: '2026-01-01T00:00:00Z' }]
    end

    def new_scvmm_vm_checkpoint(**kwargs)
      @calls << [:new_scvmm_vm_checkpoint, kwargs]
      { id: CP_ID, name: kwargs[:name] || 'auto' }
    end

    def restore_scvmm_vm_checkpoint(**kwargs)
      @calls << [:restore_scvmm_vm_checkpoint, kwargs]
      { restored: true }
    end

    def remove_scvmm_vm_checkpoint(**kwargs)
      @calls << [:remove_scvmm_vm_checkpoint, kwargs]
      { removed: true }
    end
  end

  def build_cr(mode: 'direct')
    cr = ForemanHyperv::Hyperv.new(name: 'test-cr', url: CR_URL, user: 'u', password: 'p')
    cr.hyperv_management_mode = mode
    cr
  end

  def direct_vm(service)
    stub('vm', id: VM_ID, computer_name: NODE, service: service)
  end

  # ---- the list ----------------------------------------------------------------

  def test_the_direct_list_rides_the_machines_own_service_at_its_node
    service = ServiceDouble.new
    cr = build_cr

    rows = cr.vm_checkpoints(direct_vm(service))

    assert_equal [[:get_vm_checkpoints, { vm_id: VM_ID, computer_name: NODE }]], service.calls,
                 'the list rides the machine\'s service, routed to the node hosting it'
    assert_equal 'before-upgrade', rows.first[:name]
  end

  def test_the_scvmm_list_rides_the_endpoint_client
    client = ClientDouble.new
    cr = build_cr(mode: 'scvmm')
    cr.stubs(:client).returns(client)

    rows = cr.vm_checkpoints(stub('vm', id: VM_ID, scvmm_id: SCVMM_ID))

    assert_equal [[:get_scvmm_vm_checkpoints, { id: VM_ID, scvmm_id: SCVMM_ID }]], client.calls,
                 'the SCVMM pair rides the endpoint client; fog resolves the machine'
    assert_equal 'before-upgrade', rows.first[:name]
  end

  # ---- the removal -------------------------------------------------------------

  def test_the_direct_removal_validates_both_ids_and_rides_the_machines_service
    service = ServiceDouble.new
    cr = build_cr
    vm = direct_vm(service)
    cr.expects(:find_vm_for_change).once.returns(vm)

    assert_same vm, cr.remove_vm_checkpoint(VM_ID, CP_ID), 'the caller needs no second read for the name'

    assert_equal [[:remove_vm_checkpoint, { vm_id: VM_ID, id: CP_ID, computer_name: NODE }]], service.calls,
                 'fog\'s remover carries the checkpoint as :id — the machine\'s own vocabulary'
  end

  def test_the_scvmm_removal_rides_the_endpoint_client
    client = ClientDouble.new
    cr = build_cr(mode: 'scvmm')
    cr.stubs(:client).returns(client)
    cr.stubs(:find_vm_for_change).returns(stub('vm', id: VM_ID, scvmm_id: SCVMM_ID))

    cr.remove_vm_checkpoint(VM_ID, CP_ID)

    assert_equal [[:remove_scvmm_vm_checkpoint, { id: VM_ID, checkpoint_id: CP_ID, scvmm_id: SCVMM_ID }]],
                 client.calls
  end

  def test_a_refusal_before_any_wire_names_the_identifier_it_refused
    service = ServiceDouble.new
    cr = build_cr

    assert_raises(ForemanHyperv::UnsafeIdentifier) { cr.remove_vm_checkpoint(VM_ID, 'not-a-guid') }
    assert_raises(ForemanHyperv::UnsafeIdentifier) { cr.remove_vm_checkpoint('not-a-guid', CP_ID) }

    assert_empty service.calls, 'nothing was asked of the host with an identifier the door refused'
  end

  # ---- create and revert -------------------------------------------------------

  def test_direct_create_and_revert_checkpoint
    service = ServiceDouble.new
    cr = build_cr
    vm = direct_vm(service)
    cr.expects(:find_vm_for_change).twice.returns(vm)
    cr.expects(:invalidate_power_window).once

    assert_same vm, cr.create_vm_checkpoint(VM_ID, name: ' pre-patch ')
    assert_same vm, cr.revert_vm_checkpoint(VM_ID, CP_ID)

    assert_equal [
      [:new_vm_checkpoint, { vm_id: VM_ID, name: 'pre-patch', computer_name: NODE }],
      [:restore_vm_checkpoint, { vm_id: VM_ID, id: CP_ID, computer_name: NODE }]
    ], service.calls
  end

  def test_scvmm_create_and_revert_checkpoint
    client = ClientDouble.new
    cr = build_cr(mode: 'scvmm')
    cr.stubs(:client).returns(client)
    cr.stubs(:find_vm_for_change).returns(stub('vm', id: VM_ID, scvmm_id: SCVMM_ID))
    cr.expects(:invalidate_power_window).once

    cr.create_vm_checkpoint(VM_ID, name: 'pre-patch')
    cr.revert_vm_checkpoint(VM_ID, CP_ID)

    assert_equal [
      [:new_scvmm_vm_checkpoint, { id: VM_ID, name: 'pre-patch', scvmm_id: SCVMM_ID }],
      [:restore_scvmm_vm_checkpoint, { id: VM_ID, checkpoint_id: CP_ID, scvmm_id: SCVMM_ID }]
    ], client.calls
  end
end
