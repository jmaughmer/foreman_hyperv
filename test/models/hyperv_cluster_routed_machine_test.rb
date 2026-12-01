# frozen_string_literal: true

require 'test_helper'

# PowerManager::Virt wraps find_vm_by_uuid in a hard 15-second Timeout, and
# no fresh WinRM session to a cluster node fits that window (measured on a
# WS2025 lab over an 850 ms link: the endpoint answers NotFound for clustered
# machines in 5.5 s, the role read takes ~16 s, and a routed read ~27 s).
# The window wraps only the constructor, so a machine the cluster routed
# recently answers with ClusterRoutedMachine — nothing dialed until something
# asks, every answer read from the named node, and a refused identity
# re-read through the cluster role exactly once.
class HypervClusterRoutedMachineTest < ActiveSupport::TestCase
  CR_URL = 'http://node1.lab.example.com:5985/wsman'.freeze
  VM_GUID = '94f8b7b0-2a1d-4a1d-9f2e-6c0f1d2e3a4b'
  IDENTITY = '192.0.2.72'.freeze

  # A fog servers collection answering get(); errors shifts one prepared
  # error per call, so a stale-identity leg raises before the re-route.
  class ServersDouble
    attr_reader :calls

    def initialize(vm:, errors: [])
      @vm = vm
      @errors = errors
      @calls = []
    end

    def get(uuid, computer_name: nil)
      @calls << [uuid, computer_name]
      raise @errors.shift unless @errors.empty?

      @vm
    end
  end

  class FogDouble
    attr_reader :servers

    def initialize(servers)
      @servers = servers
    end
  end

  class VmDouble
    attr_reader :saw, :teardowns

    def initialize(state: :Running)
      @state = state
      @saw = []
      @teardowns = []
    end

    def state
      @state
    end

    def stop
      @saw << :stop
      true
    end

    def reload
      @saw << :reload
      self
    end

    # Fog::Hyperv::Compute::Server#teardown takes ONLY keyword arguments
    # (delete_vhd_paths:, underlying:); a proxy that folds them into a
    # positional hash dies as ArgumentError "given 1, expected 0" — measured
    # when a host delete destroyed through a cluster-routed machine.
    def teardown(delete_vhd_paths: [], underlying: false)
      @teardowns << { delete_vhd_paths: delete_vhd_paths, underlying: underlying }
      true
    end
  end

  setup do
    @vm = VmDouble.new
    @servers = ServersDouble.new(vm: @vm)
    @cr = ForemanHyperv::Hyperv.new(name: 'lab-cr', url: CR_URL, user: 'u', password: 'p')
    @cr.stubs(:id).returns(7)
    @cr.stubs(:client).returns(FogDouble.new(@servers))
    @cr.stubs(:bootdisk_ticket).returns(nil)
  end

  teardown do
    # The scoped test re-stubs the id after warming, so drop under the id the
    # warm actually used: a leaked warm route would hand the next test a lazy
    # machine it never asked for.
    @cr.stubs(:id).returns(7)
    @cr.drop_cluster_route(VM_GUID)
  end

  def warm
    @cr.cache_cluster_route(VM_GUID, IDENTITY)
  end

  def test_a_warmed_route_answers_the_finder_without_dialing_anything
    warm

    machine = @cr.find_vm_by_uuid(VM_GUID)

    assert_kind_of ForemanHyperv::ClusterRoutedMachine, machine
    assert_empty @servers.calls,
                 'the Virt constructor window is the whole budget: the finder must answer without a call'
    refute machine.nil?, 'a machine is never the NotFound the endpoint answered'
  end

  def test_the_ride_claim_outranks_the_cached_route
    warm
    @cr.stubs(:bootdisk_ticket).returns({ 'node' => 'NODE2' })

    assert_kind_of ForemanHyperv::BootdiskRideMachine, @cr.find_vm_by_uuid(VM_GUID)
  end

  def test_without_a_warmed_route_the_finder_reads_eagerly_as_before
    real = VmDouble.new
    @cr.stubs(:find_real_vm_by_uuid).returns(real)

    assert_same real, @cr.find_vm_by_uuid(VM_GUID)
    assert_empty @servers.calls
  end

  def test_reads_and_writes_reach_the_named_node_once_and_stay_there
    warm

    machine = @cr.find_vm_by_uuid(VM_GUID)

    assert_equal :Running, machine.state
    assert_equal true, machine.stop
    assert_equal [[VM_GUID, IDENTITY]], @servers.calls,
                 'one routed read serves the machine until its owner changes'
    assert_includes @vm.saw, :stop
  end

  def test_reload_passes_through_so_fresh_state_is_a_fresh_read
    warm
    machine = @cr.find_vm_by_uuid(VM_GUID)

    machine.reload

    assert_includes @vm.saw, :reload,
                    'PowerManager reloads before every state read; the routed row does that, honestly'
  end

  def test_a_refused_identity_re_reads_through_the_role_and_replaces_the_route
    warm
    stale = ServersDouble.new(vm: @vm, errors: [Fog::Errors::NotFound.new('gone from the cached endpoint')])
    @cr.stubs(:client).returns(FogDouble.new(stale))
    rerouted = VmDouble.new(state: :Off)
    @cr.expects(:read_clustered_vm).with(VM_GUID).returns(rerouted)

    machine = @cr.find_vm_by_uuid(VM_GUID)

    assert_equal :Off, machine.state
    assert_nil @cr.cluster_route_identity(VM_GUID),
               'the refused route is dropped; only the role-reread path may warm a new one'
  end

  def test_a_refused_identity_with_no_role_owner_raises_the_machine_level_error
    warm
    stale = ServersDouble.new(vm: @vm, errors: [Fog::Errors::NotFound.new('gone from the cached endpoint')])
    @cr.stubs(:client).returns(FogDouble.new(stale))
    @cr.stubs(:read_clustered_vm).returns(nil)

    machine = @cr.find_vm_by_uuid(VM_GUID)

    assert_raises(Fog::Errors::NotFound) { machine.state }
  end

  def test_keyword_arguments_reach_the_routed_model_as_keywords_not_a_positional_hash
    warm

    machine = @cr.find_vm_by_uuid(VM_GUID)

    assert_equal true, machine.teardown(delete_vhd_paths: ['C:\vhd1.vhdx'], underlying: true)
    assert_equal [{ delete_vhd_paths: ['C:\vhd1.vhdx'], underlying: true }], @vm.teardowns,
                 'Ruby 3 keeps keywords and positional hashes apart: fog teardown accepts only '\
                 'keywords, and a proxy that folds them over dies mid-destroy'
  end

  def test_the_route_cache_is_scoped_to_the_machine
    warm
    @cr.stubs(:id).returns(8)

    assert_nil @cr.cluster_route_identity(VM_GUID),
               'one compute resource must not answer another resource\'s machine'
  end
end
