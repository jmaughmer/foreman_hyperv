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

  setup do
    skip 'Needs the Foreman test boot' unless FOREMAN_BOOT || (defined?(Rails) && Rails.application)
    skip 'Needs foreman-tasks' unless defined?(ForemanTasks::Task)

    @previous_cache = Rails.cache
    Rails.cache = TestSupport::FakeCacheStore.new
    @compute = ForemanHyperv::Hyperv.new(name: 'ride-test', url: 'http://hyperv.example.com:5985',
                                         user: 'u', password: 'p')
    @compute.stubs(:id).returns(7)
    @ride = @compute.bootdisk_ride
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
    result = @ride.finish(ticket.key) do |claimed|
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
    @ride.claim(UUID, { vm_id: UUID, nonce: 'ride-nonce' })
    prefix = ForemanHyperv::BootdiskTickets
    Rails.cache.write("#{prefix::BOOTDISK_POWER_PREFIX}#{UUID.downcase}", true)

    assert_nil @ride.active?(UUID)

    assert_nil Rails.cache.read("#{prefix::BOOTDISK_TICKET_PREFIX}#{UUID.downcase}")
    assert_nil Rails.cache.read("#{prefix::BOOTDISK_POWER_PREFIX}#{UUID.downcase}")
    assert_nil Rails.cache.read("#{prefix::BOOTDISK_TASK_PREFIX}#{UUID.downcase}")
  end

  test 'an old stopped task preserves its live replacement claim' do
    prefix = ForemanHyperv::BootdiskTickets
    ForemanTasks.stubs(:async_task).returns(stub(id: 'ep-old'), stub(id: 'ep-new'))
    @ride.claim(UUID, { vm_id: UUID, nonce: 'old-nonce' })
    discarded_nonces = []
    ForemanHyperv::BootdiskTransfer.stubs(:discard).with do |nonce|
      discarded_nonces << nonce
      true
    end
    ForemanTasks::Task.stubs(:find_by).with do |id:|
      next false unless id == 'ep-old'

      @ride.claim(UUID, { vm_id: UUID, nonce: 'new-nonce' })
      Rails.cache.write("#{prefix::BOOTDISK_POWER_PREFIX}#{UUID.downcase}", true)
      true
    end.returns(stub(state: 'stopped'))
    ForemanTasks::Task.stubs(:find_by).with(id: 'ep-new').returns(stub(state: 'running'))

    replacement = @ride.active?(UUID)

    refute_nil replacement
    assert_equal 'new-nonce', replacement[:nonce]
    assert_equal ['old-nonce'], discarded_nonces
    assert_equal 'new-nonce', Rails.cache.read("#{prefix::BOOTDISK_TICKET_PREFIX}#{UUID.downcase}")[:nonce]
    assert_equal 'ep-new', Rails.cache.read("#{prefix::BOOTDISK_TASK_PREFIX}#{UUID.downcase}")
    assert Rails.cache.read("#{prefix::BOOTDISK_POWER_PREFIX}#{UUID.downcase}")
  end

  test 'a stale finish preserves the replacement claim and its power' do
    prefix = ForemanHyperv::BootdiskTickets
    ForemanTasks.stubs(:async_task).returns(stub(id: 'ep-old'), stub(id: 'ep-new'))
    old = @ride.claim(UUID, { vm_id: UUID, nonce: 'old-nonce' })
    discarded_nonces = []
    ForemanHyperv::BootdiskTransfer.stubs(:discard).with do |nonce|
      discarded_nonces << nonce
      true
    end
    finished = nil

    result = @ride.finish(old.key) do |claimed|
      finished = claimed
      @ride.claim(UUID, { vm_id: UUID, nonce: 'new-nonce' })
      Rails.cache.write("#{prefix::BOOTDISK_POWER_PREFIX}#{UUID.downcase}", true)
      :finished
    end

    assert_equal :finished, result
    assert_nil finished.power_requested
    assert_equal ['old-nonce'], discarded_nonces
    assert_equal 'new-nonce', Rails.cache.read("#{prefix::BOOTDISK_TICKET_PREFIX}#{UUID.downcase}")[:nonce]
    assert_equal 'ep-new', Rails.cache.read("#{prefix::BOOTDISK_TASK_PREFIX}#{UUID.downcase}")
    assert Rails.cache.read("#{prefix::BOOTDISK_POWER_PREFIX}#{UUID.downcase}")
  end

  test 'a stale abandon preserves the replacement claim' do
    prefix = ForemanHyperv::BootdiskTickets
    ForemanTasks.stubs(:async_task).returns(stub(id: 'ep-old'), stub(id: 'ep-new'))
    old = @ride.claim(UUID, { vm_id: UUID, nonce: 'old-nonce' })
    @ride.claim(UUID, { vm_id: UUID, nonce: 'new-nonce' })
    Rails.cache.write("#{prefix::BOOTDISK_POWER_PREFIX}#{UUID.downcase}", true)
    ForemanHyperv::BootdiskTransfer.expects(:discard).with('old-nonce')

    @ride.abandon(old)

    assert_equal 'new-nonce', Rails.cache.read("#{prefix::BOOTDISK_TICKET_PREFIX}#{UUID.downcase}")[:nonce]
    assert_equal 'ep-new', Rails.cache.read("#{prefix::BOOTDISK_TASK_PREFIX}#{UUID.downcase}")
    assert Rails.cache.read("#{prefix::BOOTDISK_POWER_PREFIX}#{UUID.downcase}")
  end

  test 'an SCVMM rebuild claim rides the durable identity alias' do
    scvmm_id = '2b7d9e01-4c6a-4f88-9d21-0a5c3e7f6b42'
    @compute.hyperv_management_mode = 'scvmm'
    prefix = ForemanHyperv::BootdiskTickets
    alias_key = "#{prefix::BOOTDISK_ALIAS_PREFIX}7/#{UUID.downcase}"
    Rails.cache.write(alias_key, scvmm_id.downcase)
    staged = ForemanHyperv::BootdiskTransfer::Staged.new(
      nonce: 'rebuild-nonce', url: 'https://example.com/rebuild-nonce.iso', sha256: 'a' * 64, bytes: 123
    )
    ForemanHyperv::BootdiskTransfer.stubs(:ensure_roots!)
    ForemanHyperv::BootdiskTransfer.stubs(:stage).returns(staged)
    ForemanTasks.stubs(:async_task).returns(stub(id: 'ep-rebuild'))
    ForemanTasks::Task.stubs(:find_by).returns(stub(state: 'running'))

    assert_equal 123, @compute.iso_upload(__FILE__, UUID)

    ticket_key = "#{prefix::BOOTDISK_TICKET_PREFIX}#{scvmm_id.downcase}"
    power_key = "#{prefix::BOOTDISK_POWER_PREFIX}#{scvmm_id.downcase}"
    assert_equal 'rebuild-nonce', Rails.cache.read(ticket_key)[:nonce]
    assert_nil Rails.cache.read("#{prefix::BOOTDISK_TICKET_PREFIX}#{UUID.downcase}")
    claimed = @compute.live_bootdisk_ticket(UUID)
    refute_nil claimed
    assert_equal UUID, claimed[:vm_id]
    assert_equal scvmm_id, claimed.canonical_id
    assert @compute.start_vm(UUID)
    assert Rails.cache.read(power_key)
  end

  test 'a raw VMId claim falls back under a durable SCVMM alias' do
    scvmm_id = '2b7d9e01-4c6a-4f88-9d21-0a5c3e7f6b42'
    @compute.hyperv_management_mode = 'scvmm'
    prefix = ForemanHyperv::BootdiskTickets
    alias_key = "#{prefix::BOOTDISK_ALIAS_PREFIX}7/#{UUID.downcase}"
    raw_ticket_key = "#{prefix::BOOTDISK_TICKET_PREFIX}#{UUID.downcase}"
    canonical_ticket_key = "#{prefix::BOOTDISK_TICKET_PREFIX}#{scvmm_id.downcase}"
    raw_power_key = "#{prefix::BOOTDISK_POWER_PREFIX}#{UUID.downcase}"
    canonical_power_key = "#{prefix::BOOTDISK_POWER_PREFIX}#{scvmm_id.downcase}"
    raw_task_key = "#{prefix::BOOTDISK_TASK_PREFIX}#{UUID.downcase}"
    canonical_task_key = "#{prefix::BOOTDISK_TASK_PREFIX}#{scvmm_id.downcase}"
    Rails.cache.write(alias_key, scvmm_id.downcase)
    Rails.cache.write(raw_ticket_key, { vm_id: UUID, nonce: 'raw-nonce' })
    Rails.cache.write(raw_task_key, 'ep-raw')
    Rails.cache.write(raw_power_key, true)
    ForemanTasks::Task.stubs(:find_by).with(id: 'ep-raw').returns(stub(state: 'running'))
    ForemanHyperv::BootdiskTransfer.expects(:discard).with('raw-nonce')

    claimed = @compute.live_bootdisk_ticket(UUID)
    refute_nil claimed
    assert_equal raw_ticket_key, claimed.key
    assert_equal scvmm_id, claimed.canonical_id
    assert @compute.start_vm(UUID)
    assert Rails.cache.read(raw_power_key)
    assert_nil Rails.cache.read(canonical_power_key)

    finished = nil
    @ride.finish(raw_ticket_key) do |ticket|
      finished = ticket
      :finished
    end

    assert finished.power_requested
    keys = [raw_ticket_key, canonical_ticket_key, raw_power_key, canonical_power_key,
            raw_task_key, canonical_task_key]
    keys.each do |key|
      assert_nil Rails.cache.read(key), "expected #{key} to be retired"
    end
    assert_equal scvmm_id.downcase, Rails.cache.read(alias_key)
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
    assert_equal 'ep-alias', Rails.cache.read("#{ForemanHyperv::BootdiskTickets::BOOTDISK_TASK_PREFIX}#{UUID.downcase}")
    assert_equal ticket.key, @ride.active?(UUID).key
  ensure
    Rails.cache.define_singleton_method(:read, original_read) if original_read
  end

  test 'finish preserves canonical identity for string-key cache tickets' do
    prefix = ForemanHyperv::BootdiskTickets
    ticket_key = "#{prefix::BOOTDISK_TICKET_PREFIX}#{UUID.downcase}"
    power_key = "#{prefix::BOOTDISK_POWER_PREFIX}#{UUID.downcase}"
    Rails.cache.write(ticket_key, { 'vm_id' => UUID, 'nonce' => 'string-nonce' })
    Rails.cache.write(power_key, true)
    ForemanHyperv::BootdiskTransfer.stubs(:discard)
    claimed = nil

    result = @ride.finish(ticket_key) do |ticket|
      claimed = ticket
      :finished
    end

    assert_equal :finished, result
    assert_equal UUID, claimed.canonical_id
    assert_equal UUID, claimed[:vm_id]
    assert claimed.power_requested
    assert_nil Rails.cache.read(ticket_key)
    assert_nil Rails.cache.read(power_key)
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
    scvmm_id = '2b7d9e01-4c6a-4f88-9d21-0a5c3e7f6b42'
    raw, canonical = seed_dual_claims(scvmm_id)
    ForemanHyperv::BootdiskTransfer.stubs(:discard)
    finished = nil

    result = @ride.finish(canonical[:ticket], 'canonical-new') do |ticket|
      finished = ticket
      :finished
    end

    assert_equal :finished, result
    assert finished.power_requested
    [raw, canonical].each { |keys| keys.each_value { |key| assert_nil Rails.cache.read(key) } }
    assert_equal scvmm_id, Rails.cache.read(alias_key(UUID))
  end

  test 'stale raw finish and abandon preserve the canonical replacement' do
    scvmm_id = '2b7d9e01-4c6a-4f88-9d21-0a5c3e7f6b42'
    raw, canonical = seed_dual_claims(scvmm_id)
    ForemanHyperv::BootdiskTransfer.stubs(:discard)

    assert_raises(ForemanHyperv::OperationRefused) do
      @ride.finish(raw[:ticket], 'raw-old') { flunk 'a stale raw task must not yield' }
    end
    assert_equal 'canonical-new', Rails.cache.read(canonical[:ticket])[:nonce]
    assert_equal 'ep-canonical', Rails.cache.read(canonical[:task])
    assert Rails.cache.read(canonical[:power])
    raw.each_value { |key| assert_nil Rails.cache.read(key) }

    Rails.cache.store.clear
    raw, canonical = seed_dual_claims(scvmm_id, raw_nonce: 'raw-old-2', canonical_nonce: 'canonical-new-2')
    @ride.abandon({ vm_id: UUID, nonce: 'raw-old-2' })
    assert_equal 'canonical-new-2', Rails.cache.read(canonical[:ticket])[:nonce]
    assert_equal 'ep-canonical', Rails.cache.read(canonical[:task])
    assert Rails.cache.read(canonical[:power])
    raw.each_value { |key| assert_nil Rails.cache.read(key) }
  end

  test 'current canonical stopped and paused tasks retire both identities' do
    scvmm_id = '2b7d9e01-4c6a-4f88-9d21-0a5c3e7f6b42'
    %w[stopped paused].each do |state|
      Rails.cache.store.clear
      raw, canonical = seed_dual_claims(scvmm_id, canonical_nonce: "canonical-#{state}")
      ForemanTasks::Task.stubs(:find_by).with(id: 'ep-canonical').returns(stub(state: state))
      ForemanHyperv::BootdiskTransfer.stubs(:discard)

      assert_nil @ride.active?(UUID)
      [raw, canonical].each { |keys| keys.each_value { |key| assert_nil Rails.cache.read(key) } }
      assert_equal scvmm_id, Rails.cache.read(alias_key(UUID))
      ForemanTasks::Task.unstub(:find_by)
    end
  end

  test 'an old task token cannot consume a replacement ticket' do
    ForemanTasks.stubs(:async_task).returns(stub(id: 'ep-old'), stub(id: 'ep-new'))
    old = @ride.claim(UUID, { vm_id: UUID, nonce: 'old-nonce' })
    @ride.claim(UUID, { vm_id: UUID, nonce: 'new-nonce' })
    ForemanHyperv::BootdiskTransfer.expects(:discard).with('old-nonce')
    yielded = false

    assert_raises(ForemanHyperv::OperationRefused) do
      @ride.finish(old.key, old[:claim_token]) { yielded = true }
    end

    refute yielded
    assert_equal 'new-nonce', Rails.cache.read(old.key)[:nonce]
    assert_equal 'ep-new', Rails.cache.read("#{ForemanHyperv::BootdiskTickets::BOOTDISK_TASK_PREFIX}#{UUID.downcase}")
  end

  test 'a replacement between exact retirement keys survives TTL expiry' do
    ForemanTasks.stubs(:async_task).returns(stub(id: 'ep-old'), stub(id: 'ep-new'))
    old = @ride.claim(UUID, { vm_id: UUID, nonce: 'old-nonce' })
    prefix = ForemanHyperv::BootdiskTickets
    power_key = "#{prefix::BOOTDISK_POWER_PREFIX}#{UUID.downcase}"
    digest = Digest::SHA256.hexdigest(old[:claim_token])
    ticket_key = "#{prefix::BOOTDISK_TICKET_PREFIX}7/#{UUID.downcase}/claim/#{digest}"
    lock_key = Rails.cache.store.keys.find { |key| key.include?('/active/') }
    assert lock_key
    Rails.cache.write(power_key, true)
    original_delete = Rails.cache.method(:delete)
    ride = @ride
    replaced = false
    Rails.cache.define_singleton_method(:delete) do |key, **opts|
      result = original_delete.call(key, **opts)
      if key.to_s == ticket_key && !replaced
        replaced = true
        original_delete.call(lock_key)
        ride.claim(UUID, { vm_id: UUID, nonce: 'new-nonce' })
        Rails.cache.write(power_key, true)
      end
      result
    end
    ForemanHyperv::BootdiskTransfer.stubs(:discard)

    assert_equal :finished, @ride.finish(old.key, old[:claim_token]) { :finished }
    assert replaced
    assert_equal 'new-nonce', Rails.cache.read(old.key)[:nonce]
    assert_equal 'ep-new', Rails.cache.read("#{prefix::BOOTDISK_TASK_PREFIX}#{UUID.downcase}")
    assert Rails.cache.read(power_key)
  ensure
    Rails.cache.define_singleton_method(:delete, original_delete) if original_delete
  end

  test 'native claim records use generation and SHA256 token keys' do
    ticket = @ride.claim(UUID, vm_id: UUID, nonce: 'native-nonce')
    assert ticket
    refute_equal 'native-nonce', ticket[:claim_token]
    keys = exact_keys(UUID, ticket[:claim_token])
    digest = Digest::SHA256.hexdigest(ticket[:claim_token])

    assert Rails.cache.read(keys[:ticket]).is_a?(Hash)
    assert_equal ticket.task_id, Rails.cache.read(keys[:task])
    assert(Rails.cache.store.keys.any? { |key| key.include?('/generation/') && key.end_with?("/active/#{digest}") })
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
    refute_nil t8
  end

  test 'claim fails closed without the native cache increment' do
    Rails.cache.stubs(:increment).raises(NoMethodError.new('increment unavailable'))

    assert_raises(ForemanHyperv::OperationRefused) { @ride.claim(UUID, vm_id: UUID, nonce: 'no-increment') }
    assert_empty Rails.cache.store.keys.grep(%r{/claim/})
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

  test 'stale native abandon retires only the captured generation' do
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
    prefix = ForemanHyperv::BootdiskTickets
    {
      ticket: "#{prefix::BOOTDISK_TICKET_PREFIX}7/#{identity.downcase}",
      task: "#{prefix::BOOTDISK_TASK_PREFIX}7/#{identity.downcase}",
      power: "#{prefix::BOOTDISK_POWER_PREFIX}7/#{identity.downcase}"
    }
  end

  def ride_keys(identity)
    prefix = ForemanHyperv::BootdiskTickets
    {
      ticket: "#{prefix::BOOTDISK_TICKET_PREFIX}#{identity.downcase}",
      task: "#{prefix::BOOTDISK_TASK_PREFIX}#{identity.downcase}",
      power: "#{prefix::BOOTDISK_POWER_PREFIX}#{identity.downcase}"
    }
  end

  def alias_key(identity)
    "#{ForemanHyperv::BootdiskTickets::BOOTDISK_ALIAS_PREFIX}7/#{identity.downcase}"
  end

  def seed_dual_claims(scvmm_id, raw_nonce: 'raw-old', canonical_nonce: 'canonical-new')
    raw = ride_keys(UUID)
    canonical = ride_keys(scvmm_id)
    Rails.cache.write(alias_key(UUID), scvmm_id)
    Rails.cache.write(raw[:ticket], { vm_id: UUID, nonce: raw_nonce })
    Rails.cache.write(canonical[:ticket], { vm_id: UUID, nonce: canonical_nonce })
    Rails.cache.write(raw[:task], 'ep-raw')
    Rails.cache.write(canonical[:task], 'ep-canonical')
    Rails.cache.write(raw[:power], true)
    Rails.cache.write(canonical[:power], true)
    [raw, canonical]
  end
end
