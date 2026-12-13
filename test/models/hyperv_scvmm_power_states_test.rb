# frozen_string_literal: true

require 'test_helper'
require 'active_support/test_case'
require_relative '../support/fake_cache_store'

# The SCVMM power window: ONE fleet read answers every status lookup from a
# short snapshot, the lookup is tri-state (known / missing / unavailable),
# power mutations invalidate immediately, and the status machine answers the
# badge's timeout without a per-VM dial. The cold poll and the background
# refresh run through the synchronous test mode.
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

# A fog double answering the fleet states read, counting the calls.
class StatesFog
  attr_reader :calls

  def initialize(states:, error: nil)
    @states = states
    @error = error
    @calls = 0
  end

  def get_scvmm_vm_states # rubocop:disable Naming/AccessorMethodName -- the contract names the read
    @calls += 1
    raise @error if @error

    @states
  end
end

class HypervScvmmPowerStatesTest < ActiveSupport::TestCase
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

  # ---- the fleet read: the snapshot and the hint cache fill together -------------

  def test_the_fleet_read_populates_the_snapshot_and_the_hint_cache
    cr = build_scvmm_cr
    states = [{ id: VM_GUID, scvmm_id: SCVMM_ID, state: 'PowerOff' },
              { id: OTHER_GUID, scvmm_id: 'scvmm-2', state: 'Running' }]
    fog = StatesFog.new(states: states)
    cr.stubs(:client).returns(fog)

    with_fake_cache do
      cr.scvmm_power_states_refresh

      assert_equal 1, fog.calls
      cache = Rails.cache
      assert cache.store.keys.any? { |key| key.include?(VM_GUID.downcase) && key.include?('scvmm-id/') },
             'the fleet read fills the hint cache too — every row names both identities'

      verdict, state = cr.scvmm_power_state_lookup(VM_GUID)
      assert_equal %i[known Off], [verdict, state], 'the raw wire status maps through the one vocabulary'

      verdict, state = cr.scvmm_power_state_lookup(OTHER_GUID)
      assert_equal %i[known Running], [verdict, state]

      verdict, state = cr.scvmm_power_state_lookup('c3d4e5f6-a7b8-4c9d-0e1f-2a3b4c5d6e')
      assert_equal [:missing, nil], [verdict, state], 'a machine the fleet read does not name is absent'
    end
  end

  # ---- invalidation: a mutation the snapshot predates speaks no more -------------

  def test_a_power_mutation_invalidates_the_window_it_precedes
    cr = build_scvmm_cr
    fog = StatesFog.new(states: [{ id: VM_GUID, scvmm_id: SCVMM_ID, state: 'PowerOff' }])
    cr.stubs(:client).returns(fog)

    with_fake_cache do
      cr.scvmm_power_states_refresh
      assert_equal :known, cr.scvmm_power_state_lookup(VM_GUID).first

      cr.invalidate_scvmm_power_window

      @lookup_resource = cr
      with_synchronous_background do
        verdict, state = cr.scvmm_power_state_lookup(VM_GUID)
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
      cr.scvmm_power_states_refresh
      entry = Rails.cache.store[snapshot_key]
      entry[:started_at] = Time.now.utc.to_f - 20

      @lookup_resource = cr
      with_synchronous_background do
        verdict, state = cr.scvmm_power_state_lookup(VM_GUID)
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
        machine = ForemanHyperv::ScvmmStatusMachine.new(cr, VM_GUID)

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
      cr.scvmm_power_states_refresh
      machine = ForemanHyperv::ScvmmStatusMachine.new(cr, VM_GUID)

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
      cr.scvmm_power_states_refresh
      machine = ForemanHyperv::ScvmmStatusMachine.new(cr, VM_GUID)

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
      cr.scvmm_power_states_refresh
      machine = ForemanHyperv::ScvmmStatusMachine.new(cr, VM_GUID)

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
    cr.expects(:invalidate_scvmm_power_window).once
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
