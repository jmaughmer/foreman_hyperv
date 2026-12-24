# frozen_string_literal: true

module ForemanHyperv
  # Owns the life of one asynchronous boot-disk transfer. The compute resource
  # retains the key and alias adapters so existing cache readers stay compatible.
  class BootdiskRide
    def initialize(compute_resource)
      @compute_resource = compute_resource
    end

    def claim(vm_id, attributes)
      canonical = canonical_id(vm_id)
      clear_deferred_state(vm_id)
      clear_deferred_state(canonical) unless canonical == vm_id
      key = ticket_key(canonical)
      Rails.cache.write(key, attributes, expires_in: BootdiskTickets::BOOTDISK_TICKET_TTL)
      claimed = RideTicket.new(key: key, vm_id: vm_id, canonical_id: canonical, attributes: attributes)
      task = dispatch(key)
      return nil unless task

      remember_task(canonical, task)
      claimed
    end

    # rubocop:disable-next Style/ReturnNilInPredicateMethodDefinition
    def active?(vm_id)
      canonical = canonical_id(vm_id)
      claimed, claim_id = ticket_for(vm_id, canonical)
      return nil unless claimed

      task_id = Rails.cache.read(task_key(claim_id))
      return claimed if task_id.blank? || !defined?(ForemanTasks::Task)

      task = ForemanTasks::Task.find_by(id: task_id)
      return claimed if task && %w[stopped paused].exclude?(task.state)

      abandon(vm_id)
      nil
    end

    def defer_power(vm_id)
      return false unless active?(vm_id)

      canonical = canonical_id(vm_id)
      Rails.cache.write(power_key(canonical), true, expires_in: BootdiskTickets::BOOTDISK_TICKET_TTL)
      return true if active?(vm_id)

      Rails.cache.delete(power_key(canonical))
      false
    end

    def finish(ticket_key)
      raw = Rails.cache.read(ticket_key)
      raise ForemanHyperv::OperationRefused, BootdiskProvisioning::BOOTDISK_CLAIM_GONE_REFUSAL if raw.blank?

      attributes = raw.with_indifferent_access
      claimed = ride_ticket(ticket_key, canonical_id(attributes[:vm_id]), attributes)
      result = yield(claimed)
      consume_power(claimed)
      result
    ensure
      abandon(claimed) if claimed
    end

    def abandon(vm_id_or_ticket)
      claimed = coerce_ticket(vm_id_or_ticket)
      vm_id = claimed ? claimed.vm_id : vm_id_or_ticket
      BootdiskTransfer.discard(claimed[:nonce]) if claimed && claimed[:nonce].present?
      release_claim(vm_id)
    rescue StandardError => e
      logger.warn "Hyperv #{@compute_resource.name}: retiring the boot disk ride for #{vm_id} failed (#{e.message})"
    end

    private

    def ride_ticket(key, canonical, raw)
      attributes = raw.with_indifferent_access
      RideTicket.new(key: key, vm_id: attributes[:vm_id] || canonical, canonical_id: canonical,
                     attributes: attributes)
    end

    def coerce_ticket(value)
      return value if value.is_a?(RideTicket)
      return if value.blank?

      if value.is_a?(Hash)
        attributes = value.with_indifferent_access
        vm_id = attributes[:vm_id]
        return ride_ticket(ticket_key(vm_id), canonical_id(vm_id), attributes)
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

      [ride_ticket(ticket_key(claim_id), canonical, raw), claim_id]
    end

    def consume_power(ticket)
      Rails.cache.delete(ticket.key)
      power = Rails.cache.read(power_key(ticket.canonical_id))
      power = Rails.cache.read(power_key(ticket.vm_id)) if power.blank? && ticket.canonical_id != ticket.vm_id
      ticket.power_requested = power
      [ticket.canonical_id, ticket.vm_id].uniq.each do |claim_id|
        Rails.cache.delete(task_key(claim_id))
        Rails.cache.delete(power_key(claim_id))
      end
    end

    def clear_deferred_state(vm_id)
      Rails.cache.delete(power_key(vm_id))
      Rails.cache.delete(task_key(vm_id))
    end

    def dispatch(key)
      ForemanTasks.async_task(ForemanHyperv::BootdiskPull, @compute_resource.id, key)
    rescue StandardError => e
      Rails.cache.delete(key)
      logger.warn "Hyperv #{@compute_resource.name}: the boot disk transfer task could not start " \
                  "(#{e.message}); the pull runs inline"
      nil
    end

    def remember_task(vm_id, task)
      return unless task.respond_to?(:id) && task.id.present?

      Rails.cache.write(task_key(vm_id), task.id, expires_in: BootdiskTickets::BOOTDISK_TICKET_TTL)
    rescue StandardError => e
      logger.warn "Hyperv #{@compute_resource.name}: the boot disk ride for #{vm_id} runs without a recorded task " \
                  "(#{e.message}); a stalled ride then clears only at its TTL"
    end

    def release_claim(vm_id)
      @compute_resource.send(:release_bootdisk_claim, vm_id)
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
