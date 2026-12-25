# frozen_string_literal: true

module ForemanHyperv
  # Owns the life of one asynchronous boot-disk transfer. The compute resource
  # retains the key and alias adapters so existing cache readers stay compatible.
  class BootdiskRide
    CLAIM_LOCK_ATTEMPTS = 20
    CLAIM_LOCK_RETRY_DELAY = 0.01

    def initialize(compute_resource)
      @compute_resource = compute_resource
    end

    def claim(vm_id, attributes)
      canonical = canonical_id(vm_id)
      ticket_attributes = (attributes || {}).with_indifferent_access
      token = claim_token(ticket_attributes) || SecureRandom.hex(16)
      ticket_attributes[:claim_token] = token unless claim_token(ticket_attributes)
      key = ticket_key(canonical)
      claimed = nil
      with_claim_lock(canonical) do |owner|
        keys = [vm_id, canonical].uniq.flat_map do |identity|
          [power_key(identity), task_key(identity)]
        end
        next false unless delete_keys_if_locked(keys, canonical, owner)

        Rails.cache.write(key, ticket_attributes, expires_in: BootdiskTickets::BOOTDISK_TICKET_TTL)
        next false unless claim_lock_owned?(canonical, owner)

        claimed = ride_ticket(key, canonical, ticket_attributes, claim_id: canonical)
      end
      return nil unless claimed

      task = dispatch(key, token)
      unless task
        retire_claim(claimed)
        return nil
      end

      task_id = remember_task(claimed, task)
      RideTicket.new(key: key, vm_id: vm_id, canonical_id: canonical, attributes: ticket_attributes,
                     claim_id: canonical, task_id: task_id)
    end

    def active?(vm_id)
      active_claim(vm_id, [])
    end

    def defer_power(vm_id)
      claimed = active?(vm_id)
      return false unless claimed

      !!with_claim_lock(claimed.canonical_id, attempts: CLAIM_LOCK_ATTEMPTS) do |owner|
        next false unless current_claim?(claimed)

        Rails.cache.write(power_key(claimed.claim_id), true, expires_in: BootdiskTickets::BOOTDISK_TICKET_TTL)
        claim_lock_owned?(claimed.canonical_id, owner)
      end
    end

    def finish(ticket_key, claim_token = nil)
      raw = Rails.cache.read(ticket_key)
      if raw.blank?
        BootdiskTransfer.discard(claim_token) if claim_token.present?
        raise ForemanHyperv::OperationRefused, BootdiskProvisioning::BOOTDISK_CLAIM_GONE_REFUSAL
      end

      attributes = raw.with_indifferent_access
      if claim_token.present? && claim_token != claim_token(attributes)
        BootdiskTransfer.discard(claim_token)
        raise ForemanHyperv::OperationRefused, BootdiskProvisioning::BOOTDISK_CLAIM_GONE_REFUSAL
      end

      canonical = canonical_id(attributes[:vm_id])
      claim_id = claim_id_for_ticket(ticket_key, attributes[:vm_id], canonical)
      task_id = Rails.cache.read(task_key(claim_id))
      claimed = ride_ticket(ticket_key, canonical, attributes, claim_id: claim_id, task_id: task_id)
      unless current_claim?(claimed)
        raise ForemanHyperv::OperationRefused, BootdiskProvisioning::BOOTDISK_CLAIM_GONE_REFUSAL
      end

      result = yield(claimed)
      retire_claim(claimed, consume_power: true)
      result
    ensure
      abandon(claimed) if claimed
    end

    def abandon(vm_id_or_ticket)
      claimed = coerce_ticket(vm_id_or_ticket)
      vm_id = claimed ? claimed.vm_id : vm_id_or_ticket
      BootdiskTransfer.discard(claim_token_for(claimed)) if claimed && claim_token_for(claimed).present?
      claimed ? retire_claim(claimed) : release_unconditionally(vm_id)
      true
    rescue StandardError => e
      logger.warn "Hyperv #{@compute_resource.name}: retiring the boot disk ride for #{vm_id} failed (#{e.message})"
      false
    end

    private

    def active_claim(vm_id, seen)
      canonical = canonical_id(vm_id)
      claimed, = ticket_for(vm_id, canonical)
      return nil unless claimed

      generation = [claimed.task_id, claimed[:nonce]]
      return nil if seen.include?(generation)

      seen << generation
      task_id = claimed.task_id
      return claimed if task_id.blank? || !defined?(ForemanTasks::Task)

      task = ForemanTasks::Task.find_by(id: task_id)
      return claimed if task && %w[stopped paused].exclude?(task.state)

      abandon(claimed)
      active_claim(vm_id, seen)
    end

    def ride_ticket(key, canonical, raw, claim_id:, task_id: nil)
      attributes = raw.with_indifferent_access
      RideTicket.new(key: key, vm_id: attributes[:vm_id] || canonical, canonical_id: canonical,
                     attributes: attributes, claim_id: claim_id, task_id: task_id)
    end

    def coerce_ticket(value)
      return value if value.is_a?(RideTicket)
      return if value.blank?

      if value.is_a?(Hash)
        attributes = value.with_indifferent_access
        vm_id = attributes[:vm_id]
        canonical = canonical_id(vm_id)
        claim_id = attributes[:claim_id].presence || vm_id || canonical
        task_id = Rails.cache.read(task_key(claim_id))
        return ride_ticket(ticket_key(claim_id), canonical, attributes, claim_id: claim_id, task_id: task_id)
      end

      ticket_for(value, canonical_id(value)).first
    end

    def ticket_for(vm_id, canonical)
      raw = ticket(canonical)
      claim_id = canonical
      if raw.blank? && canonical != vm_id
        claim_id = vm_id
        raw = ticket(vm_id)
      end
      return [nil, claim_id] if raw.blank?

      task_id = Rails.cache.read(task_key(claim_id))
      [ride_ticket(ticket_key(claim_id), canonical, raw, claim_id: claim_id, task_id: task_id), claim_id]
    end

    def claim_id_for_ticket(key, vm_id, canonical)
      prefix = BootdiskTickets::BOOTDISK_TICKET_PREFIX
      return key.to_s.delete_prefix(prefix) if key.to_s.start_with?(prefix)

      [vm_id, canonical].compact.find { |identity| ticket_key(identity) == key } || canonical
    end

    def current_claim?(claimed)
      current, = ticket_for(claimed.vm_id, claimed.canonical_id)
      current && same_claim?(current, claimed)
    end

    def ticket_matches?(claimed)
      claim_id = claimed.claim_id || claimed.canonical_id
      raw = Rails.cache.read(ticket_key(claim_id))
      raw.present? && claim_token(raw) == claim_token_for(claimed)
    end

    def same_claim?(left, right)
      left.key == right.key && claim_token_for(left) == claim_token_for(right)
    end

    def claim_token(raw)
      attributes = raw.with_indifferent_access
      attributes[:claim_token].presence || attributes[:nonce]
    end

    def claim_token_for(ticket)
      ticket[:claim_token].presence || ticket[:nonce]
    end

    def retire_claim(claimed, consume_power: false)
      with_claim_lock(claimed.canonical_id, attempts: CLAIM_LOCK_ATTEMPTS) do |owner|
        current, = ticket_for(claimed.vm_id, claimed.canonical_id)
        current_claim = current && same_claim?(current, claimed)
        next false unless current_claim || ticket_matches?(claimed)

        identities = current_claim ? claim_identities(claimed) : [claimed.claim_id]
        power = current_claim && consume_power ? deferred_power(claimed) : nil
        next false unless delete_claim_keys(claimed, owner, identities)

        claimed.power_requested = power if current_claim && consume_power
        true
      end
    end

    def claim_identities(claimed)
      [claimed.vm_id, claimed.canonical_id, claimed.claim_id, claimed[:raw_vm_id]].compact.uniq
    end

    def deferred_power(ticket)
      power = Rails.cache.read(power_key(ticket.canonical_id))
      power = Rails.cache.read(power_key(ticket.vm_id)) if power.blank? && ticket.canonical_id != ticket.vm_id
      power
    end

    def delete_claim_keys(claimed, owner, identities)
      keys = identities.flat_map do |identity|
        [ticket_key(identity), task_key(identity), power_key(identity)]
      end
      delete_keys_if_locked(keys, claimed.canonical_id, owner)
    end

    def release_unconditionally(vm_id)
      return true if vm_id.blank?

      canonical = canonical_id(vm_id)
      with_claim_lock(canonical, attempts: CLAIM_LOCK_ATTEMPTS) do |owner|
        keys = [vm_id, canonical].uniq.flat_map do |identity|
          [ticket_key(identity), task_key(identity), power_key(identity)]
        end
        delete_keys_if_locked(keys, canonical, owner)
      end
    end

    def delete_keys_if_locked(keys, canonical, owner)
      keys.each do |key|
        return false unless claim_lock_owned?(canonical, owner)

        Rails.cache.delete(key)
      end
      claim_lock_owned?(canonical, owner)
    end

    def dispatch(key, token)
      ForemanTasks.async_task(ForemanHyperv::BootdiskPull, @compute_resource.id, key, token)
    rescue StandardError => e
      logger.warn "Hyperv #{@compute_resource.name}: the boot disk transfer task could not start " \
                  "(#{e.message}); the pull runs inline"
      nil
    end

    def remember_task(claimed, task)
      return unless task.respond_to?(:id) && task.id.present?

      task_id = task.id
      written = with_claim_lock(claimed.canonical_id, attempts: CLAIM_LOCK_ATTEMPTS) do |owner|
        next false unless ticket_matches?(claimed)

        key = task_key(claimed.claim_id)
        Rails.cache.write(key, task_id, expires_in: BootdiskTickets::BOOTDISK_TICKET_TTL)
        unless claim_lock_owned?(claimed.canonical_id, owner)
          Rails.cache.delete(key) if Rails.cache.read(key).to_s == task_id.to_s
          next false
        end
        true
      end
      written ? task_id : nil
    rescue StandardError => e
      logger.warn "Hyperv #{@compute_resource.name}: the boot disk ride for #{claimed.vm_id} " \
                  "runs without a recorded task (#{e.message}); " \
                  'a stalled ride then clears only at its TTL'
      nil
    end

    def with_claim_lock(canonical, attempts: 1)
      owner = SecureRandom.hex(16)
      attempts.times do |attempt|
        acquired = Rails.cache.write(claim_lock_key(canonical), owner,
                                     unless_exist: true,
                                     expires_in: BootdiskTickets::BOOTDISK_CLAIM_LOCK_TTL)
        next unless acquired

        begin
          return yield(owner)
        ensure
          release_claim_lock(canonical, owner)
        end
        sleep CLAIM_LOCK_RETRY_DELAY if attempt < attempts - 1
      end
      nil
    end

    def release_claim_lock(canonical, owner)
      key = claim_lock_key(canonical)
      Rails.cache.delete(key) if Rails.cache.read(key) == owner
    rescue StandardError => e
      logger.warn "Hyperv #{@compute_resource.name}: the boot disk claim lock could not be released " \
                  "(#{e.message}); its TTL will recover it"
    end

    def claim_lock_owned?(canonical, owner)
      Rails.cache.read(claim_lock_key(canonical)) == owner
    end

    def ticket_key(vm_id)
      @compute_resource.send(:bootdisk_ticket_key, vm_id)
    end

    def power_key(vm_id)
      @compute_resource.send(:bootdisk_power_key, vm_id)
    end

    def task_key(vm_id)
      @compute_resource.send(:bootdisk_task_key, vm_id)
    end

    def claim_lock_key(vm_id)
      @compute_resource.send(:bootdisk_claim_lock_key, vm_id)
    end

    def canonical_id(vm_id)
      @compute_resource.send(:canonical_bootdisk_id, vm_id)
    rescue StandardError => e
      logger.warn "Hyperv #{@compute_resource.name}: the boot disk identity alias for #{vm_id} could not be read " \
                  "(#{e.message}); the raw claim key is used"
      vm_id
    end

    def ticket(vm_id)
      @compute_resource.send(:bootdisk_ticket, vm_id)
    end

    def logger
      @compute_resource.send(:logger)
    end
  end
end
