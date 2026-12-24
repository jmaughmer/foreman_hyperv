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
      task = dispatch(key)
      return nil unless task

      task_id = remember_task(canonical, task)
      RideTicket.new(key: key, vm_id: vm_id, canonical_id: canonical, attributes: attributes,
                     claim_id: canonical, task_id: task_id)
    end

    def active?(vm_id)
      active_claim(vm_id, [])
    end

    def defer_power(vm_id)
      claimed = active?(vm_id)
      return false unless claimed

      canonical = canonical_id(vm_id)
      claim_power_key = power_key(claimed.claim_id || canonical)
      Rails.cache.write(claim_power_key, true, expires_in: BootdiskTickets::BOOTDISK_TICKET_TTL)
      return true if active?(vm_id)

      Rails.cache.delete(claim_power_key)
      false
    end

    def finish(ticket_key)
      raw = Rails.cache.read(ticket_key)
      raise ForemanHyperv::OperationRefused, BootdiskProvisioning::BOOTDISK_CLAIM_GONE_REFUSAL if raw.blank?

      attributes = raw.with_indifferent_access
      canonical = canonical_id(attributes[:vm_id])
      claim_id = claim_id_for_ticket(ticket_key, attributes[:vm_id], canonical)
      task_id = Rails.cache.read(task_key(claim_id))
      claimed = ride_ticket(ticket_key, canonical, attributes, claim_id: claim_id, task_id: task_id)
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
      release_claim(claimed || vm_id)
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
        claim_id = vm_id || canonical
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

    def consume_power(ticket)
      return unless claim_current?(ticket)

      power = Rails.cache.read(power_key(ticket.canonical_id))
      power = Rails.cache.read(power_key(ticket.vm_id)) if power.blank? && ticket.canonical_id != ticket.vm_id
      ticket.power_requested = power
      Rails.cache.delete(ticket.key)
      [ticket.canonical_id, ticket.vm_id].uniq.each do |claim_id|
        Rails.cache.delete(task_key(claim_id))
        Rails.cache.delete(power_key(claim_id))
      end
    end

    def claim_current?(claimed)
      identities = [claimed.vm_id, claimed.canonical_id].compact.uniq
      tickets = identities.filter_map { |identity| ticket(identity) }.select(&:present?)
      task_ids = identities.filter_map { |identity| Rails.cache.read(task_key(identity)).presence }
      return false if claimed.task_id.present? && task_ids.any? { |task_id| task_id.to_s != claimed.task_id.to_s }
      return false if claimed[:vm_id].present? && ticket_mismatch?(tickets, :vm_id, claimed[:vm_id])
      return false if claimed[:nonce].present? && ticket_mismatch?(tickets, :nonce, claimed[:nonce])

      true
    end

    def ticket_mismatch?(tickets, attribute, expected)
      tickets.any? { |raw| raw.with_indifferent_access[attribute] != expected }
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
      task.id
    rescue StandardError => e
      logger.warn "Hyperv #{@compute_resource.name}: the boot disk ride for #{vm_id} runs without a recorded task " \
                  "(#{e.message}); a stalled ride then clears only at its TTL"
    end

    def release_claim(claimed_or_vm)
      if claimed_or_vm.is_a?(RideTicket)
        return false unless claim_current?(claimed_or_vm)

        @compute_resource.send(:release_bootdisk_claim, claimed_or_vm.vm_id,
                               canonical_id: claimed_or_vm.canonical_id)
      else
        @compute_resource.send(:release_bootdisk_claim, claimed_or_vm)
      end
      true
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
