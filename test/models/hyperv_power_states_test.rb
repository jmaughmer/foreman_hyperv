# frozen_string_literal: true

require 'test_helper'
require 'active_support/test_case'
require_relative '../support/fake_cache_store'

# The power window (every mode): ONE fleet read answers every status lookup
# from a short snapshot, the lookup is tri-state (known / missing /
# unavailable), power mutations invalidate immediately, and the status machine
# answers the badge's timeout without a per-VM dial. The read's shape follows
# the mode: the SCVMM control plane in one read, a stand-alone node in one
# read, a cluster one read per node. The cold poll and the background refresh
# run through the synchronous test mode.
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

# A fog double answering both fleet states reads, counting each mode's calls.
class StatesFog
  attr_reader :calls, :direct_calls

  def initialize(states:, error: nil)
    @states = states
    @error = error
    @calls = 0
    @direct_calls = 0
  end

  def get_scvmm_vm_states # rubocop:disable Naming/AccessorMethodName -- the contract names the read
    @calls += 1
    raise @error if @error

    @states
  end

  def get_vm_states(**_args)
    @direct_calls += 1
    raise @error if @error

    @states
  end

  def supports_clusters?
    false
  end
end

class HypervPowerStatesTest < ActiveSupport::TestCase
  alias assert_not refute

  CR_URL = 'http://vmm.example:5985/wsman'
  VM_GUID = 'a1b2c3d4-e5f6-4a7b-8c9d-0e1f2a3b4c70'
  OTHER_GUID = 'b2c3d4e5-f6a7-4b8c-9d0e-1f2a3b4c5d6e'
  SCVMM_ID = 'scvmm-1'

  def build_scvmm_cr
    cr = ForemanHyperv::Hyperv.new(name: 'scvmm-cr', url: CR_URL, user: 'u', password: 'p')
    cr.hyperv_management_mode = 'scvmm'
    cr.stubs(:client).returns(StatesFog.new(states: []))
    cr
  end

  def build_direct_cr
    ForemanHyperv::Hyperv.new(name: 'direct-cr', url: CR_URL, user: 'u', password: 'p')
  end

  # Swaps in a deterministic cache for the test's span.
  def with_fake_cache
    previous = Rails.cache
    Rails.cache = TestSupport::FakeCacheStore.new
    yield Rails.cache
  ensure
    Rails.cache = previous
  end

  def with_synchronous_background
    ForemanHyperv::BackgroundRead.synchronous = true
    relation = stub('relation')
    relation.stubs(:find).returns(@lookup_resource)
    ComputeResource.stubs(:unscoped).returns(relation)
    yield
  ensure
    ForemanHyperv::BackgroundRead.synchronous = false
  end

  def snapshot_key
    Rails.cache.store.keys.find do |key|
      key.start_with?('foreman_hyperv/power-states/') && key.exclude?('-inv')
    end
  end

  # ---- the SCVMM fleet read: the snapshot and the hint cache fill together -------

  def test_the_fleet_read_populates_the_snapshot_and_the_hint_cache
    cr = build_scvmm_cr
    states = [{ id: VM_GUID, scvmm_id: SCVMM_ID, state: 'PowerOff' },
              { id: OTHER_GUID, scvmm_id: 'scvmm-2', state: 'Running' }]
    fog = StatesFog.new(states: states)
    cr.stubs(:client).returns(fog)

    with_fake_cache do
      cr.power_states_refresh

      assert_equal 1, fog.calls
      cache = Rails.cache
      assert cache.store.keys.any? { |key| key.include?(VM_GUID.downcase) && key.include?('scvmm-id/') },
             'the fleet read fills the hint cache too — every row names both identities'

      verdict, state = cr.power_state_lookup(VM_GUID)
      assert_equal %i[known Off], [verdict, state], 'the raw wire status maps through the one vocabulary'

      verdict, state = cr.power_state_lookup(OTHER_GUID)
      assert_equal %i[known Running], [verdict, state]

      verdict, state = cr.power_state_lookup('c3d4e5f6-a7b8-4c9d-0e1f-2a3b4c5d6e')
      assert_equal [:missing, nil], [verdict, state], 'a machine the fleet read does not name is absent'
    end
  end

  # ---- the direct fleet reads: one read per host, one per node -------------------

  def test_the_direct_fleet_read_answers_the_whole_host_in_one_call
    cr = build_direct_cr
    rows = Array.new(20) { |index| { id: format('vm-%02d', index), state: :Running } }
    fog = StatesFog.new(states: rows)
    cr.stubs(:client).returns(fog)

    with_fake_cache do
      cr.power_states_refresh

      assert_equal 1, fog.direct_calls, 'twenty machines cost one read — never one read each'
      assert_equal %i[known Running], cr.power_state_lookup('vm-07')
      assert_equal [:missing, nil], cr.power_state_lookup('no-such-machine')
    end
  end

  def test_the_cluster_fan_out_costs_one_read_per_node
    cr = build_direct_cr
    endpoint = StatesFog.new(states: [{ id: VM_GUID, state: :Running }])
    node = StatesFog.new(states: [{ id: OTHER_GUID, state: :Off }])
    cr.stubs(:client).returns(endpoint)
    cr.stubs(:cluster_endpoint?).returns(true)
    cr.stubs(:endpoint_cluster).returns(stub('cluster'))
    cr.stubs(:cached_cluster_nodes).returns([stub('node', name: 'NODE1')])
    cr.stubs(:endpoint_serves_node?).returns(false)
    cr.stubs(:client_for_node).with('NODE1').returns(node)

    with_fake_cache do
      cr.power_states_refresh

      assert_equal 1, endpoint.direct_calls
      assert_equal 1, node.direct_calls, 'the cluster costs one read per node — and nothing per machine'
      assert_equal %i[known Running], cr.power_state_lookup(VM_GUID)
      assert_equal %i[known Off], cr.power_state_lookup(OTHER_GUID)
    end
  end

  def test_a_machine_of_a_node_that_cannot_answer_is_unavailable_and_reads_nothing
    cr = build_direct_cr
    endpoint = StatesFog.new(states: [{ id: VM_GUID, state: :Running }])
    broken = StatesFog.new(states: [], error: Fog::Hyperv::Errors::ServiceError.new('no answer'))
    cr.stubs(:client).returns(endpoint)
    cr.stubs(:cluster_endpoint?).returns(true)
    cr.stubs(:endpoint_cluster).returns(stub('cluster'))
    cr.stubs(:cached_cluster_nodes).returns([stub('node', name: 'NODE1')])
    cr.stubs(:endpoint_serves_node?).returns(false)
    cr.stubs(:client_for_node).returns(broken)

    with_fake_cache do
      cr.power_states_refresh

      assert_equal %i[known Running], cr.power_state_lookup(VM_GUID),
                   'the answering sources still speak'
      cr.expects(:find_real_vm_by_uuid).never
      assert_equal [:unavailable, nil], cr.power_state_lookup(OTHER_GUID)
      assert_nil ForemanHyperv::StatusMachine.new(cr, OTHER_GUID).state
    end
  end

  # Without the node list, or with an unknown cluster state, a machine of another node looks
  # missing as well.
  def test_a_cluster_whose_nodes_are_unknown_reports_no_machine_as_missing
    { cached_cluster_nodes: ->(cr) { cr.stubs(:cached_cluster_nodes).raises(Fog::Hyperv::Errors::ServiceError, 'no') },
      endpoint_cluster: ->(cr) { cr.stubs(:endpoint_cluster).returns(nil) },
      cluster_probe: lambda { |cr|
        cr.unstub(:cluster_endpoint?)
        cr.client.stubs(:supports_clusters?).returns(nil)
      } }.each do |source, breaks|
      cr = cluster_cr(StatesFog.new(states: [{ id: VM_GUID, state: :Running }]))
      breaks.call(cr)

      with_fake_cache do
        cr.power_states_refresh

        assert_equal %i[known Running], cr.power_state_lookup(VM_GUID), source
        assert_equal [:unavailable, nil], cr.power_state_lookup(OTHER_GUID), source
      end
    end
  end

  def test_states_whose_read_began_before_a_power_action_are_ignored
    cr = build_direct_cr
    fog = StatesFog.new(states: [{ id: VM_GUID, state: :Running }])
    cr.stubs(:client).returns(fog)
    during_read = lambda do
      travel 1.second
      cr.invalidate_power_window
      travel 1.second
    end
    fog.define_singleton_method(:get_vm_states) do |**args|
      super(**args).tap { during_read.call }
    end

    with_fake_cache do
      freeze_time do
        cr.power_states_refresh

        assert_nil cr.send(:power_states_snapshot)
      end
    end
  end

  def cluster_cr(endpoint)
    cr = build_direct_cr
    cr.stubs(:client).returns(endpoint)
    cr.stubs(:cluster_endpoint?).returns(true)
    cr.stubs(:endpoint_cluster).returns(stub('cluster'))
    cr.stubs(:cached_cluster_nodes).returns([stub('node', name: 'NODE1')])
    cr.stubs(:endpoint_serves_node?).returns(false)
    cr
  end

  def test_a_node_whose_client_cannot_be_opened_costs_its_own_rows
    cr = cluster_cr(StatesFog.new(states: [{ id: VM_GUID, state: :Running }]))
    cr.stubs(:client_for_node).raises(ForemanHyperv::OperationRefused, 'no address')

    assert_equal [VM_GUID], cr.send(:power_states_read).first.pluck(:id)
  end

  def test_an_endpoint_that_does_not_answer_raises_instead_of_reporting_the_nodes_alone
    error = Fog::Hyperv::Errors::ServiceError.new('no answer')
    cr = cluster_cr(StatesFog.new(states: [], error: error))
    cr.stubs(:client_for_node).returns(StatesFog.new(states: [{ id: OTHER_GUID, state: :Off }]))

    assert_same error, assert_raises(Fog::Hyperv::Errors::ServiceError) { cr.send(:power_states_read) }
  end

  def test_a_direct_power_mutation_invalidates_the_window
    cr = build_direct_cr
    fog = StatesFog.new(states: [{ id: VM_GUID, state: :Running }])
    cr.stubs(:client).returns(fog)

    with_fake_cache do
      cr.power_states_refresh
      assert_equal :known, cr.power_state_lookup(VM_GUID).first

      cr.invalidate_power_window

      @lookup_resource = cr
      with_synchronous_background do
        verdict, state = cr.power_state_lookup(VM_GUID)
        assert_equal %i[known Running], [verdict, state],
                     'the invalidated window re-reads behind the lookup and answers again'
      end
      assert_equal 2, fog.direct_calls, 'the refresh ran exactly once more'
    end
  end

  # ---- invalidation: a mutation the snapshot predates speaks no more -------------

  def test_a_power_mutation_invalidates_the_window_it_precedes
    cr = build_scvmm_cr
    fog = StatesFog.new(states: [{ id: VM_GUID, scvmm_id: SCVMM_ID, state: 'PowerOff' }])
    cr.stubs(:client).returns(fog)

    with_fake_cache do
      cr.power_states_refresh
      assert_equal :known, cr.power_state_lookup(VM_GUID).first

      cr.invalidate_power_window

      @lookup_resource = cr
      with_synchronous_background do
        verdict, state = cr.power_state_lookup(VM_GUID)
        assert_equal %i[known Off], [verdict, state],
                     'the invalidated window re-reads behind the lookup and answers again'
      end
      assert_equal 2, fog.calls, 'the refresh ran exactly once more'
    end
  end

  def test_a_window_past_the_fresh_window_refreshes_behind_the_answer
    cr = build_scvmm_cr
    fog = StatesFog.new(states: [{ id: VM_GUID, scvmm_id: SCVMM_ID, state: 'Running' }])
    cr.stubs(:client).returns(fog)

    with_fake_cache do
      cr.power_states_refresh
      entry = Rails.cache.store[snapshot_key]
      entry[:started_at] = Time.now.utc.to_f - 20

      @lookup_resource = cr
      with_synchronous_background do
        verdict, state = cr.power_state_lookup(VM_GUID)
        assert_equal %i[known Running], [verdict, state], 'the aged window still answers'
      end
      assert_equal 2, fog.calls, 'and refreshed behind the answer'
    end
  end

  # ---- the cold window: one coalesced refresh, a brief poll, never a dial storm --

  def test_a_cold_window_that_cannot_read_answers_unavailable
    cr = build_scvmm_cr
    fog = StatesFog.new(states: [], error: Fog::Hyperv::Errors::ServiceError.new('no answer'))
    cr.stubs(:client).returns(fog)

    with_fake_cache do
      @lookup_resource = cr
      with_synchronous_background do
        machine = ForemanHyperv::StatusMachine.new(cr, VM_GUID)

        assert_nil machine.ready?
        assert_nil machine.state, 'the window answers unknown, never a guess — and the lookup memoizes'
      end
    end
    assert_equal 1, fog.calls, 'one coalesced refresh, however many answers the machine asks for'
  end

  # ---- the status machine: the window answers, absence delegates -----------------

  def test_the_status_machine_answers_the_window_without_dialing
    cr = build_scvmm_cr
    fog = StatesFog.new(states: [{ id: VM_GUID, scvmm_id: SCVMM_ID, state: 'Running' }])
    cr.stubs(:client).returns(fog)

    with_fake_cache do
      cr.power_states_refresh
      machine = ForemanHyperv::StatusMachine.new(cr, VM_GUID)

      assert machine.ready?
      assert_equal :Running, machine.state

      machine.reload
      assert_equal :Running, machine.state, 'the reload re-evaluates the window, never the wire'
    end
  end

  def test_the_status_machine_off_state_is_not_ready
    cr = build_scvmm_cr
    fog = StatesFog.new(states: [{ id: VM_GUID, scvmm_id: SCVMM_ID, state: 'PowerOff' }])
    cr.stubs(:client).returns(fog)

    with_fake_cache do
      cr.power_states_refresh
      machine = ForemanHyperv::StatusMachine.new(cr, VM_GUID)

      assert_not machine.ready?
      assert_equal :Off, machine.state
    end
  end

  def test_the_status_machine_delegates_a_proven_absence_to_the_real_read
    cr = build_scvmm_cr
    fog = StatesFog.new(states: [])
    cr.stubs(:client).returns(fog)
    real = stub('real', ready?: true, state: :Running)
    cr.stubs(:find_real_vm_by_uuid).with(VM_GUID).returns(real)

    with_fake_cache do
      cr.power_states_refresh
      machine = ForemanHyperv::StatusMachine.new(cr, VM_GUID)

      assert machine.ready?, 'a proven absence delegates to the real read'
      assert_equal :Running, machine.state
    end
  end

  # ---- the window contract: the flag, the extension, the invalidation seam -------

  def test_the_status_window_flag_restores_even_when_the_read_raises
    assert_not ForemanHyperv::StatusWindow.open?

    begin
      ForemanHyperv::StatusWindow.open { raise 'boom' }
    rescue RuntimeError
      nil
    end

    assert_not ForemanHyperv::StatusWindow.open?, 'the ensure restores the flag through the unwind'
  end

  def test_the_power_status_extension_opens_the_window_around_the_read
    klass = Class.new do
      def power_state
        ForemanHyperv::StatusWindow.open?
      end
    end
    klass.prepend(ForemanHyperv::PowerStatusExtension)

    assert klass.new.power_state, 'the badge\'s read runs inside the window'
    assert_not ForemanHyperv::StatusWindow.open?
  end

  def test_the_power_mutations_invalidate_the_window
    dummy = Class.new do
      attr_reader :host

      def initialize(host)
        @host = host
      end

      def default_action(_action)
        :done
      end
    end
    dummy.prepend(ForemanHyperv::PowerManagerVirtExtension)

    cr = build_scvmm_cr
    cr.expects(:invalidate_power_window).once
    host = stub('host', compute_resource: cr)

    assert_equal :done, dummy.new(host).default_action(:on)
  end

  # ---- the background read: the single-flight lock coalesces the refresh --------

  def test_the_background_refresh_coalesces_behind_a_held_lock
    with_fake_cache do
      lock = "#{ForemanHyperv::BackgroundRead::LOCK_PREFIX}/test-key/7"
      Rails.cache.store[lock] = 1

      result = ForemanHyperv::BackgroundRead.start(lock, 7) { |_resource| raise 'must not run' }

      assert_not result, 'a refresh behind a held lock is coalesced away'
    end
  end
end
