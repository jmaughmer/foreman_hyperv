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

    assert_nil @ride.active?(UUID)
  end

  test 'a stopped task retires the current replacement claim and its staged bytes' do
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
      true
    end.returns(stub(state: 'stopped'))

    assert_nil @ride.active?(UUID)

    assert_equal ['new-nonce'], discarded_nonces
    prefix = ForemanHyperv::BootdiskTickets
    assert_nil Rails.cache.read("#{prefix::BOOTDISK_TICKET_PREFIX}#{UUID.downcase}")
    assert_nil Rails.cache.read("#{prefix::BOOTDISK_POWER_PREFIX}#{UUID.downcase}")
    assert_nil Rails.cache.read("#{prefix::BOOTDISK_TASK_PREFIX}#{UUID.downcase}")
  end

  test 'the finder uses the ride adapter without dialing the machine' do
    ForemanTasks.stubs(:async_task).returns(stub(id: 'ep-ride'))
    ForemanTasks::Task.stubs(:find_by).returns(stub(state: 'running'))
    @ride.claim(UUID, { vm_id: UUID })

    machine = @compute.find_vm_by_uuid(UUID)

    assert_instance_of ForemanHyperv::BootdiskRideMachine, machine
    assert_equal :Off, machine.state
  end
end
