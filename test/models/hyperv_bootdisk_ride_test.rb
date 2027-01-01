# frozen_string_literal: true

require 'test_helper'
require 'active_support/test_case'
require_relative '../support/fake_cache_store'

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

class HypervBootdiskRideTest < ActiveSupport::TestCase
  UUID = '1c51c4ee-df90-4cee-a9f7-218888711248'
  SCVMM_ID = '2b7d9e01-4c6a-4f88-9d21-0a5c3e7f6b42'

  setup do
    skip 'Needs the Foreman test boot' unless FOREMAN_BOOT || (defined?(Rails) && Rails.application)
    skip 'Needs foreman-tasks' unless defined?(ForemanTasks::Task)

    @previous_cache = Rails.cache
    Rails.cache = TestSupport::FakeCacheStore.new
    @compute = ForemanHyperv::Hyperv.new(name: 'ride-test', url: 'http://hyperv.example.com:5985',
                                         user: 'u', password: 'p')
    @compute.stubs(:id).returns(7)
    @ride = @compute.bootdisk_ride
    # One layer below async_task, so an expectation on async_task stays as strict. A real
    # task would run on behind the next tests and hold the database connections they need.
    ForemanTasks.stubs(:trigger_task).returns(stub(id: nil))
  end

  teardown do
    Rails.cache = @previous_cache
  end

  test 'the public ride keeps the claimed identity and consumes deferred power' do
    ForemanTasks.stubs(:async_task).returns(stub(id: 'ep-ride'))
    ForemanTasks::Task.stubs(:find_by).returns(stub(state: 'running'))
    ticket = @ride.claim(UUID, { vm_id: UUID, nonce: 'ride-nonce' })

    assert_instance_of ForemanHyperv::RideTicket, ticket
    assert_equal UUID, ticket[:vm_id]
    assert_equal ticket.key, @ride.active?(UUID).key
    assert @ride.defer_power(UUID)

    finished = nil
    result = @ride.finish(ticket.key, ticket[:claim_token]) do |claimed|
      finished = claimed
      :finished
    end

    assert_equal :finished, result
    assert finished.power_requested
    assert_nil @ride.active?(UUID)
  end

  test 'a stopped task retires the claim and its staged bytes' do
    ForemanTasks.stubs(:async_task).returns(stub(id: 'ep-stopped'))
    ForemanTasks::Task.stubs(:find_by).returns(stub(state: 'stopped'))
    ForemanHyperv::BootdiskTransfer.expects(:discard).with('ride-nonce')
    ticket = @ride.claim(UUID, { vm_id: UUID, nonce: 'ride-nonce' })
    assert_equal true, @ride.defer_power(UUID)

    assert_nil @ride.active?(UUID)

    assert_retired(UUID, ticket)
  end

  test 'an old stopped task preserves its live replacement claim' do
    ForemanTasks.stubs(:async_task).returns(stub(id: 'ep-old'), stub(id: 'ep-new'))
    @ride.claim(UUID, { vm_id: UUID, nonce: 'old-nonce' })
    discarded_nonces = record_discards
    ForemanTasks::Task.stubs(:find_by).with do |id:|
      next false unless id == 'ep-old'

      @ride.claim(UUID, { vm_id: UUID, nonce: 'new-nonce' })
      @ride.defer_power(UUID)
      true
    end.returns(stub(state: 'stopped'))
    ForemanTasks::Task.stubs(:find_by).with(id: 'ep-new').returns(stub(state: 'running'))

    replacement = @ride.active?(UUID)

    refute_nil replacement
    assert_equal 'new-nonce', replacement[:nonce]
    assert_equal ['old-nonce'], discarded_nonces
    assert_live(UUID, replacement, nonce: 'new-nonce', task: 'ep-new')
  end

  test 'a stale finish preserves the replacement claim and its power' do
    ForemanTasks.stubs(:async_task).returns(stub(id: 'ep-old'), stub(id: 'ep-new'))
    old = @ride.claim(UUID, { vm_id: UUID, nonce: 'old-nonce' })
    discarded_nonces = record_discards
    finished = replacement = nil

    result = @ride.finish(old.key, old[:claim_token]) do |claimed|
      finished = claimed
      replacement = @ride.claim(UUID, { vm_id: UUID, nonce: 'new-nonce' })
      @ride.defer_power(UUID)
      :finished
    end

    assert_equal :finished, result
    assert_nil finished.power_requested
    assert_equal ['old-nonce'], discarded_nonces
    assert_live(UUID, replacement, nonce: 'new-nonce', task: 'ep-new')
  end

  test 'a stale abandon preserves the replacement claim' do
    ForemanTasks.stubs(:async_task).returns(stub(id: 'ep-old'), stub(id: 'ep-new'))
    old = @ride.claim(UUID, { vm_id: UUID, nonce: 'old-nonce' })
    replacement = @ride.claim(UUID, { vm_id: UUID, nonce: 'new-nonce' })
    @ride.defer_power(UUID)
    ForemanHyperv::BootdiskTransfer.expects(:discard).with('old-nonce')

    @ride.abandon(old)

    assert_live(UUID, replacement, nonce: 'new-nonce', task: 'ep-new')
  end

  test 'an SCVMM rebuild claim rides the durable identity alias' do
    @compute.hyperv_management_mode = 'scvmm'
    Rails.cache.write(alias_key(UUID), SCVMM_ID)
    staged = ForemanHyperv::BootdiskTransfer::Staged.new(
      nonce: 'rebuild-nonce', url: 'https://example.com/rebuild-nonce.iso', sha256: 'a' * 64, bytes: 123
    )
    ForemanHyperv::BootdiskTransfer.stubs(:ensure_roots!)
    ForemanHyperv::BootdiskTransfer.stubs(:stage).returns(staged)
    ForemanTasks.stubs(:async_task).returns(stub(id: 'ep-rebuild'))
    ForemanTasks::Task.stubs(:find_by).returns(stub(state: 'running'))

    assert_equal 123, @compute.iso_upload(__FILE__, UUID)

    claimed = @compute.bootdisk_ride.active?(UUID)
    refute_nil claimed
    assert_equal UUID, claimed[:vm_id]
    assert_equal SCVMM_ID, claimed.canonical_id
    assert_equal scoped_ride_keys(SCVMM_ID)[:ticket], claimed.key
    assert_empty Rails.cache.store.keys.grep(%r{bootdisk_pull/7/#{UUID}})
    assert @compute.start_vm(UUID)
    assert_live(SCVMM_ID, claimed, nonce: 'rebuild-nonce', task: 'ep-rebuild')
  end

  test 'a VMId claim stays reachable when the SCVMM alias lands after it' do
    @compute.hyperv_management_mode = 'scvmm'
    ForemanTasks.stubs(:async_task).returns(stub(id: 'ep-raw'))
    ForemanTasks::Task.stubs(:find_by).with(id: 'ep-raw').returns(stub(state: 'running'))
    ForemanHyperv::BootdiskTransfer.expects(:discard).with('raw-nonce')
    raw = @ride.claim(UUID, { vm_id: UUID, nonce: 'raw-nonce' })
    @ride.write_alias(UUID, SCVMM_ID)

    claimed = @compute.bootdisk_ride.active?(UUID)
    refute_nil claimed, 'the alias must not hide the claim the machine already has'
    assert_equal raw.key, claimed.key
    assert_equal SCVMM_ID, claimed.canonical_id
    assert @compute.start_vm(UUID)
    assert_live(UUID, raw, nonce: 'raw-nonce', task: 'ep-raw')

    finished = nil
    @ride.finish(raw.key, raw[:claim_token]) do |ticket|
      finished = ticket
      :finished
    end

    assert finished.power_requested
    assert_retired(UUID, raw)
    assert_equal SCVMM_ID, Rails.cache.read(alias_key(UUID))
  end

  test 'a create-time SCVMM claim is found under the VMId once the alias lands' do
    ForemanTasks.stubs(:async_task).returns(stub(id: 'ep-create'))
    ForemanTasks::Task.stubs(:find_by).returns(stub(state: 'running'))
    ticket = @ride.claim(SCVMM_ID, { vm_id: SCVMM_ID, nonce: 'create-nonce' })
    assert_nil @ride.active?(UUID)

    @ride.write_alias(UUID, SCVMM_ID)

    assert_equal 'create-nonce', @ride.active?(UUID)[:nonce]
    assert_equal true, @ride.defer_power(UUID)
    assert_live(SCVMM_ID, ticket, nonce: 'create-nonce', task: 'ep-create')
  end

  test 'an alias read failure after dispatch leaves a usable claim' do
    original_read = Rails.cache.method(:read)
    dispatched = false
    Rails.cache.define_singleton_method(:read) do |key, **opts|
      raise 'alias cache unavailable' if dispatched && key.to_s.include?('/bootdisk_alias/')

      original_read.call(key, **opts)
    end
    ForemanTasks.stubs(:async_task).with do |_klass, _cr_id, _key|
      dispatched = true
      true
    end.returns(stub(id: 'ep-alias'))
    ForemanTasks::Task.stubs(:find_by).returns(stub(state: 'running'))

    ticket = @ride.claim(UUID, { vm_id: UUID, nonce: 'alias-nonce' })

    refute_nil ticket
    assert_equal UUID, ticket.canonical_id
    assert_equal 'ep-alias', Rails.cache.read(exact_keys(UUID, ticket[:claim_token])[:task])
    assert_equal ticket.key, @ride.active?(UUID).key
  ensure
    Rails.cache.define_singleton_method(:read, original_read) if original_read
  end

  test 'finish preserves canonical identity for string-key cache tickets' do
    ticket = @ride.claim(UUID, { vm_id: UUID, nonce: 'string-nonce' })
    @ride.defer_power(UUID)
    key = exact_keys(UUID, ticket[:claim_token])[:ticket]
    Rails.cache.write(key, {}.merge(Rails.cache.read(key).to_h))
    ForemanHyperv::BootdiskTransfer.stubs(:discard)
    claimed = nil

    result = @ride.finish(ticket.key, ticket[:claim_token]) do |yielded|
      claimed = yielded
      :finished
    end

    assert_equal :finished, result
    assert_equal UUID, claimed.canonical_id
    assert_equal UUID, claimed[:vm_id]
    assert claimed.power_requested
    assert_retired(UUID, ticket)
  end

  test 'the finder uses the ride adapter without dialing the machine' do
    ForemanTasks.stubs(:async_task).returns(stub(id: 'ep-ride'))
    ForemanTasks::Task.stubs(:find_by).returns(stub(state: 'running'))
    @ride.claim(UUID, { vm_id: UUID })

    machine = @compute.find_vm_by_uuid(UUID)

    assert_instance_of ForemanHyperv::BootdiskRideMachine, machine
    assert_equal :Off, machine.state
  end

  test 'canonical finish retires dual identity claims and preserves the alias' do
    raw, canonical = claim_under_both_identities
    ForemanHyperv::BootdiskTransfer.stubs(:discard)
    finished = nil

    result = @ride.finish(canonical.key, canonical[:claim_token]) do |ticket|
      finished = ticket
      :finished
    end

    assert_equal :finished, result
    assert finished.power_requested
    assert_retired(UUID, raw)
    assert_retired(SCVMM_ID, canonical)
    assert_nil @ride.active?(UUID)
    assert_equal false, @ride.defer_power(UUID)
    assert_equal SCVMM_ID, Rails.cache.read(alias_key(UUID))
  end

  test 'stale raw finish and abandon preserve the canonical replacement' do
    raw, canonical = claim_under_both_identities
    discarded_nonces = record_discards

    assert_raises(ForemanHyperv::OperationRefused) do
      @ride.finish(raw.key, raw[:claim_token]) { flunk 'a stale raw task must not yield' }
    end
    assert_live(SCVMM_ID, canonical, nonce: 'canonical-new', task: 'ep-canonical')
    assert_retired(UUID, raw)
    assert_equal ['raw-old'], discarded_nonces

    Rails.cache.store.clear
    raw, canonical = claim_under_both_identities
    @ride.abandon(raw)
    assert_live(SCVMM_ID, canonical, nonce: 'canonical-new', task: 'ep-canonical')
    assert_retired(UUID, raw)
  end

  test 'current canonical stopped and paused tasks retire both identities' do
    %w[stopped paused].each do |state|
      Rails.cache.store.clear
      raw, canonical = claim_under_both_identities
      ForemanTasks::Task.stubs(:find_by).with(id: 'ep-canonical').returns(stub(state: state))
      ForemanHyperv::BootdiskTransfer.stubs(:discard)

      assert_nil @ride.active?(UUID)
      assert_retired(UUID, raw)
      assert_retired(SCVMM_ID, canonical)
      assert_equal SCVMM_ID, Rails.cache.read(alias_key(UUID))
      ForemanTasks::Task.unstub(:find_by)
    end
  end

  test 'an old task token cannot consume a replacement ticket' do
    ForemanTasks.stubs(:async_task).returns(stub(id: 'ep-old'), stub(id: 'ep-new'))
    old = @ride.claim(UUID, { vm_id: UUID, nonce: 'old-nonce' })
    replacement = @ride.claim(UUID, { vm_id: UUID, nonce: 'new-nonce' })
    @ride.defer_power(UUID)
    ForemanHyperv::BootdiskTransfer.expects(:discard).with('old-nonce')
    yielded = false

    assert_raises(ForemanHyperv::OperationRefused) do
      @ride.finish(old.key, old[:claim_token]) { yielded = true }
    end

    refute yielded
    assert_live(UUID, replacement, nonce: 'new-nonce', task: 'ep-new')
  end

  test 'a replacement between exact retirement keys survives TTL expiry' do
    ForemanTasks.stubs(:async_task).returns(stub(id: 'ep-old'), stub(id: 'ep-new'))
    old = @ride.claim(UUID, { vm_id: UUID, nonce: 'old-nonce' })
    ticket_key = exact_keys(UUID, old[:claim_token])[:ticket]
    original_delete = Rails.cache.method(:delete)
    ride = @ride
    replacement = nil
    Rails.cache.define_singleton_method(:delete) do |key, **opts|
      result = original_delete.call(key, **opts)
      if key.to_s == ticket_key && replacement.nil?
        replacement = ride.claim(UUID, { vm_id: UUID, nonce: 'new-nonce' })
        ride.defer_power(UUID)
      end
      result
    end
    ForemanHyperv::BootdiskTransfer.stubs(:discard)

    assert_equal :finished, @ride.finish(old.key, old[:claim_token]) { :finished }
    assert replacement
    assert_live(UUID, replacement, nonce: 'new-nonce', task: 'ep-new')
  ensure
    Rails.cache.define_singleton_method(:delete, original_delete) if original_delete
  end

  test 'claim records use SHA256 token keys and the pointer names the current one' do
    ticket = @ride.claim(UUID, vm_id: UUID, nonce: 'native-nonce')
    assert ticket
    refute_equal 'native-nonce', ticket[:claim_token]
    keys = exact_keys(UUID, ticket[:claim_token])
    digest = Digest::SHA256.hexdigest(ticket[:claim_token])

    assert Rails.cache.read(keys[:ticket]).is_a?(Hash)
    assert_equal ticket.task_id, Rails.cache.read(keys[:task])
    assert_equal digest, Rails.cache.read("#{scoped_ride_keys(UUID)[:ticket]}/current")
    assert @ride.defer_power(UUID)
    assert_equal true, Rails.cache.read(keys[:power])

    ForemanHyperv::BootdiskTransfer.expects(:discard).with('native-nonce')
    assert_equal :finished, @ride.finish(ticket.key, ticket[:claim_token]) { :finished }
    assert_nil Rails.cache.read(keys[:ticket])
    assert_nil Rails.cache.read(keys[:task])
    assert_nil Rails.cache.read(keys[:power])
    assert_nil @ride.active?(UUID)
  end

  test 'mismatched claim token leaves active claim and staged ISO intact' do
    ForemanTasks.stubs(:async_task).returns(stub(id: 'ep-active'))
    ForemanTasks::Task.stubs(:find_by).returns(stub(state: 'running'))
    active = @ride.claim(UUID, vm_id: UUID, nonce: 'live-iso-nonce')
    ForemanHyperv::BootdiskTransfer.expects(:discard).never

    assert_raises(ForemanHyperv::OperationRefused) do
      @ride.finish(active.key, 'wrong-claim-token') { flunk 'mismatched token must not yield' }
    end

    assert_equal 'live-iso-nonce', @ride.active?(UUID)[:nonce]
    assert Rails.cache.read(exact_keys(UUID, active[:claim_token])[:ticket])
  end

  test 'a finish without a token is refused and leaves the claim alone' do
    ForemanTasks.stubs(:async_task).returns(stub(id: 'ep-active'))
    active = @ride.claim(UUID, vm_id: UUID, nonce: 'live-iso-nonce')
    @ride.defer_power(UUID)
    ForemanHyperv::BootdiskTransfer.expects(:discard).never

    [nil, ''].each do |token|
      assert_raises(ForemanHyperv::OperationRefused) do
        @ride.finish(active.key, token) { flunk 'a finish without a token must not yield' }
      end
    end

    assert_live(UUID, active, nonce: 'live-iso-nonce', task: 'ep-active')
  end

  test 'the task receives the scoped ticket key, and nothing is written outside that scope' do
    dispatched_key = nil
    ForemanTasks.stubs(:async_task).with do |_klass, _cr_id, key, _token|
      dispatched_key = key
      true
    end.returns(stub(id: 'ep-scoped'))

    ticket = @ride.claim(UUID, vm_id: UUID, nonce: 'scoped-nonce')
    @ride.defer_power(UUID)

    assert_equal scoped_ride_keys(UUID)[:ticket], dispatched_key
    assert_equal dispatched_key, ticket.key
    assert_empty(Rails.cache.store.keys.grep_v(%r{\Aforeman_hyperv/bootdisk_[a-z]+/7/}))
  end

  test 'a claim released while the power mark is written refuses the power step' do
    ForemanTasks.stubs(:async_task).returns(stub(id: 'ep-released'))
    ticket = @ride.claim(UUID, vm_id: UUID, nonce: 'released-nonce')
    keys = exact_keys(UUID, ticket[:claim_token])
    original_write = Rails.cache.method(:write)
    Rails.cache.define_singleton_method(:write) do |key, value, options = nil, **opts|
      delete(keys[:ticket]) if key == keys[:power]
      original_write.call(key, value, options, **opts)
    end

    assert_equal :unsafe, @ride.defer_power(UUID)
  ensure
    Rails.cache.define_singleton_method(:write, original_write) if original_write
  end

  test 'a power step that lands while the finish retires is never accepted and then lost' do
    ForemanTasks.stubs(:async_task).returns(stub(id: 'ep-finishing'))
    ticket = @ride.claim(UUID, vm_id: UUID, nonce: 'finishing-nonce')
    power_key = exact_keys(UUID, ticket[:claim_token])[:power]
    original_read = Rails.cache.method(:read)
    ride = @ride
    deferred = :never_asked
    Rails.cache.define_singleton_method(:read) do |key, **opts|
      value = original_read.call(key, **opts)
      if key == power_key && deferred == :never_asked
        deferred = nil
        deferred = ride.defer_power(UUID)
      end
      value
    end
    finished = nil

    @ride.finish(ticket.key, ticket[:claim_token]) { |claimed| finished = claimed }

    assert_nil finished.power_requested
    assert_equal false, deferred, 'the finish read no mark, so the power step must start the machine itself'
  ensure
    Rails.cache.define_singleton_method(:read, original_read) if original_read
  end

  test 'claim dispatches an independent claim token separate from the staged nonce' do
    dispatched_token = nil
    ForemanTasks.stubs(:async_task).with do |_klass, _cr_id, _key, token|
      dispatched_token = token
      true
    end.returns(stub(id: 'ep-sep'))
    ForemanTasks::Task.stubs(:find_by).returns(stub(state: 'running'))

    ticket = @ride.claim(UUID, vm_id: UUID, nonce: 'http-download-nonce')

    refute_nil dispatched_token
    refute_equal 'http-download-nonce', dispatched_token
    assert_equal dispatched_token, ticket[:claim_token]
  end

  test 'claims are isolated across compute resources with different ids' do
    other = ForemanHyperv::Hyperv.new(name: 'other-cr', url: 'http://other.example.com:5985', user: 'u', password: 'p')
    other.stubs(:id).returns(8)
    ForemanTasks.stubs(:async_task).returns(stub(id: 'ep-cr7'), stub(id: 'ep-cr8'))
    ForemanTasks::Task.stubs(:find_by).returns(stub(state: 'running'))

    t7 = @ride.claim(UUID, vm_id: UUID, nonce: 'nonce-cr7')
    t8 = other.bootdisk_ride.claim(UUID, vm_id: UUID, nonce: 'nonce-cr8')

    assert_equal 'nonce-cr7', @ride.active?(UUID)[:nonce]
    assert_equal 'nonce-cr8', other.bootdisk_ride.active?(UUID)[:nonce]
    assert_equal :finished, @ride.finish(t7.key, t7[:claim_token]) { :finished }
    assert_nil @ride.active?(UUID)
    assert_equal 'nonce-cr8', other.bootdisk_ride.active?(UUID)[:nonce]
    assert_raises(ForemanHyperv::OperationRefused) { @ride.finish(t8.key, t8[:claim_token]) }
    assert_equal 'nonce-cr8', other.bootdisk_ride.active?(UUID)[:nonce]
  end

  test 'claim fails closed when the cache keeps nothing' do
    Rails.cache = ActiveSupport::Cache::NullStore.new
    ForemanTasks.expects(:async_task).never

    assert_raises(ForemanHyperv::OperationRefused) { @ride.claim(UUID, vm_id: UUID, nonce: 'null-store') }
  end

  test 'a pointer write that fails after landing leaves no claim for a power step to wait on' do
    ForemanTasks.expects(:async_task).never
    original_write = Rails.cache.method(:write)
    Rails.cache.define_singleton_method(:write) do |key, *args, **opts|
      written = original_write.call(key, *args, **opts)
      key.end_with?('/current') ? false : written
    end

    assert_raises(ForemanHyperv::OperationRefused) { @ride.claim(UUID, vm_id: UUID, nonce: 'late-write') }

    assert_equal false, @ride.defer_power(UUID)
  ensure
    Rails.cache.define_singleton_method(:write, original_write) if original_write
  end

  test 'claim fails closed when a record cannot be written' do
    ForemanTasks.expects(:async_task).never
    [%r{/claim/}, %r{/current\z}].each do |refused|
      original_write = Rails.cache.method(:write)
      Rails.cache.define_singleton_method(:write) do |key, *args, **opts|
        key.match?(refused) ? false : original_write.call(key, *args, **opts)
      end

      assert_raises(ForemanHyperv::OperationRefused) { @ride.claim(UUID, vm_id: UUID, nonce: 'refused-write') }
      assert_nil @ride.active?(UUID)
    ensure
      Rails.cache.define_singleton_method(:write, original_write)
    end
  end

  test 'TTL expiry before old finish cannot delete replacement records' do
    old = @ride.claim(UUID, vm_id: UUID, nonce: 'old-ttl')
    old_keys = exact_keys(UUID, old[:claim_token])
    Rails.cache.delete(old_keys[:ticket])
    replacement = @ride.claim(UUID, vm_id: UUID, nonce: 'new-ttl')
    assert replacement
    ForemanTasks::Task.stubs(:find_by).returns(stub(state: 'running'))

    assert_raises(ForemanHyperv::OperationRefused) { @ride.finish(old.key, old[:claim_token]) }
    assert_equal 'new-ttl', @ride.active?(UUID)[:nonce]
    assert Rails.cache.read(exact_keys(UUID, replacement[:claim_token])[:ticket])
  end

  test 'a stale abandon retires only the captured claim' do
    old = @ride.claim(UUID, vm_id: UUID, nonce: 'old-abandon')
    replacement = @ride.claim(UUID, vm_id: UUID, nonce: 'new-abandon')
    assert replacement
    ForemanTasks::Task.stubs(:find_by).returns(stub(state: 'running'))

    refute @ride.abandon(old)
    assert_nil Rails.cache.read(exact_keys(UUID, old[:claim_token])[:ticket])
    assert_equal 'new-abandon', @ride.active?(UUID)[:nonce]
    assert Rails.cache.read(exact_keys(UUID, replacement[:claim_token])[:ticket])
  end

  test 'dispatch failure retires the exact claim and returns nil' do
    ForemanTasks.stubs(:async_task).returns(nil)

    assert_nil @ride.claim(UUID, vm_id: UUID, nonce: 'dispatch-failure')
    assert_empty Rails.cache.store.keys.grep(%r{/claim/})
    assert_nil @ride.active?(UUID)
  end

  def exact_keys(vm_id, token)
    keys = scoped_ride_keys(vm_id)
    digest = Digest::SHA256.hexdigest(token)
    keys.transform_values { |key| "#{key}/claim/#{digest}" }
  end

  def scoped_ride_keys(identity)
    prefix = ForemanHyperv::BootdiskClaimStore
    {
      ticket: "#{prefix::BOOTDISK_TICKET_PREFIX}7/#{identity.downcase}",
      task: "#{prefix::BOOTDISK_TASK_PREFIX}7/#{identity.downcase}",
      power: "#{prefix::BOOTDISK_POWER_PREFIX}7/#{identity.downcase}"
    }
  end

  def alias_key(identity)
    "#{ForemanHyperv::BootdiskClaimStore::BOOTDISK_ALIAS_PREFIX}7/#{identity.downcase}"
  end

  def assert_live(identity, ticket, nonce:, task:)
    keys = exact_keys(identity, ticket[:claim_token])
    assert_equal nonce, Rails.cache.read(keys[:ticket])[:nonce]
    assert_equal task, Rails.cache.read(keys[:task])
    assert_equal true, Rails.cache.read(keys[:power])
  end

  def assert_retired(identity, ticket)
    exact_keys(identity, ticket[:claim_token]).each_value do |key|
      assert_nil Rails.cache.read(key), "expected #{key} to be retired"
    end
  end

  def record_discards
    [].tap do |nonces|
      ForemanHyperv::BootdiskTransfer.stubs(:discard).with do |nonce|
        nonces << nonce
        true
      end
    end
  end

  # A rebuild claimed under the VMId, then the alias, then its replacement.
  def claim_under_both_identities
    ForemanTasks.stubs(:async_task).returns(stub(id: 'ep-raw'), stub(id: 'ep-canonical'))
    raw = @ride.claim(UUID, { vm_id: UUID, nonce: 'raw-old' })
    @ride.write_alias(UUID, SCVMM_ID)
    canonical = @ride.claim(UUID, { vm_id: UUID, nonce: 'canonical-new' })
    @ride.defer_power(UUID)
    [raw, canonical]
  end
end
