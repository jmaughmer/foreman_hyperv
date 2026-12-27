# frozen_string_literal: true

require 'securerandom'

module TestSupport
  # Boot-disk rides for tests, seeded through the claim store itself so a test
  # never spells out a cache record the store would not write.
  module RideClaims
    RECORD_PREFIXES = {
      ticket: 'foreman_hyperv/bootdisk_pull', task: 'foreman_hyperv/bootdisk_task',
      power: 'foreman_hyperv/bootdisk_power'
    }.freeze
    Resource = Struct.new(:id, :name)

    def seed_ride(vm_id, attributes = {}, task_id: nil, power: false, cr_id: 7)
      store = ForemanHyperv::BootdiskClaimStore.new(Resource.new(cr_id, 'seeded-cr'))
      claim = store.create(store.canonical_id(vm_id), { vm_id: vm_id }.merge(attributes), SecureRandom.hex(16))
      store.activate(claim)
      store.remember_task(claim, task_id) if task_id
      store.defer_power(claim) if power
      claim
    end

    # What the dispatched task does with the key and token it was handed.
    def finish_ride(compute, claim)
      compute.bootdisk_finish_pull(compute.bootdisk_ride.ticket_key(claim.claim_id), claim.token)
    end

    # The one stored record of that kind, whatever its token (FakeCacheStore only).
    def ride_record(kind, vm_id, cr_id: 7)
      prefix = "#{RECORD_PREFIXES.fetch(kind)}/#{cr_id}/#{vm_id.downcase}/claim/"
      records = Rails.cache.store.select { |key, _| key.start_with?(prefix) }.values
      raise "#{records.size} #{kind} records for #{vm_id}" if records.size > 1

      records.first
    end
  end
end
