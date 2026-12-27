# frozen_string_literal: true

module ForemanHyperv
  # Compatibility with claims written before compute-resource scoping and
  # generation-bound exact keys. Native aliases are ignored here: another CR
  # must never mistake them for its own legacy claim.
  class BootdiskLegacyClaimAdapter
    def initialize(store)
      @store = store
    end

    def current(canonical, vm_id, active_only: false)
      [canonical, vm_id].compact.uniq.each do |identity|
        key = @store.legacy_ticket_key(identity)
        raw = Rails.cache.read(key)
        next unless raw.is_a?(Hash) && !native?(raw)

        state = build_legacy_state(canonical, identity, raw, key,
                                   vm_id: vm_id, legacy_keys: legacy_keys(canonical, vm_id, identity, raw))
        return state if !active_only || state.active?
      end
      nil
    end

    def for_key(key, token = nil, vm_id: nil)
      raw = Rails.cache.read(key)
      return unless raw.is_a?(Hash) && !native?(raw)

      identity = identity_from_key(key)
      return unless identity

      attributes = raw.with_indifferent_access
      stored_token = @store.claim_token(attributes)
      return if token.present? && stored_token.present? && @store.digest(token) != @store.digest(stored_token)

      canonical = @store.canonical_id(vm_id || attributes[:vm_id] || identity)
      keys = legacy_keys_for_key(key, identity, canonical, vm_id, raw)
      build_legacy_state(canonical, identity, raw, key, vm_id: vm_id, legacy_keys: keys)
    end

    def build_legacy_state(canonical, claim_id, raw, key, options = {})
      attributes = raw.with_indifferent_access
      token = @store.claim_token(attributes)
      ForemanHyperv::BootdiskClaimStore::Claim.new(
        canonical_id: canonical, claim_id: claim_id,
        vm_id: attributes[:vm_id] || options[:vm_id] || claim_id,
        generation: nil, token: token, token_id: token.present? ? @store.digest(token) : nil,
        key: key, pointer_key: nil, active_key: nil,
        task_key: @store.legacy_task_key(claim_id), power_key: @store.legacy_power_key(claim_id),
        attributes: attributes, active: true,
        legacy_keys: options[:legacy_keys] || [key, @store.legacy_task_key(claim_id), @store.legacy_power_key(claim_id)]
      )
    end

    def migrate(legacy)
      return unless legacy&.legacy?

      generation = @store.next_generation(legacy.canonical_id)
      return unless generation

      token = @store.claim_token(legacy.attributes)
      state = @store.build_pending(legacy.canonical_id, legacy.vm_id, generation,
                                   legacy.attributes, token: token, compatibility: false)
      return unless state

      unless copy_details(legacy, state)
        @store.retire(state)
        return
      end
      return unless @store.activate(state)

      state.claim_id = legacy.claim_id
      state.legacy_keys = legacy.legacy_keys
      write_migration_aliases(state, legacy)
      state
    end

    def write_compatibility_claim(canonical, vm_id, attributes)
      [canonical, vm_id].compact.uniq.each do |identity|
        Rails.cache.delete(@store.task_key(identity))
        Rails.cache.delete(@store.power_key(identity))
        Rails.cache.delete(@store.legacy_task_key(identity))
        Rails.cache.delete(@store.legacy_power_key(identity))
        next if identity == canonical

        Rails.cache.delete(@store.ticket_key(identity))
        Rails.cache.delete(@store.legacy_ticket_key(identity))
      end
      write_alias(@store.ticket_key(canonical), attributes)
      write_alias(@store.legacy_ticket_key(canonical), attributes)
    end

    def write_task_alias(state, task_id)
      return unless @store.current_generation?(state)

      write_aliases(state, @store.method(:task_key), @store.method(:legacy_task_key), task_id)
    end

    def write_power_alias(state, power)
      return unless @store.current_generation?(state)

      write_aliases(state, @store.method(:power_key), @store.method(:legacy_power_key), power)
    end

    def retire(state, consume_power: false)
      power = consume_power && state.power_key ? Rails.cache.read(state.power_key) : nil
      retired = delete_ticket(state)
      if retired
        Rails.cache.delete(state.task_key) if state.task_key
        Rails.cache.delete(state.power_key) if state.power_key
      end
      state.legacy_keys.each { |key| Rails.cache.delete(key) }
      ForemanHyperv::BootdiskClaimStore::Retirement.new(retired: retired, power: power)
    end

    def retire_aliases(state)
      return unless @store.current_generation?(state)

      identities(state).each do |identity|
        retire_alias_set(@store.ticket_key(identity), @store.task_key(identity), @store.power_key(identity), state)
        retire_alias_set(@store.legacy_ticket_key(identity), @store.legacy_task_key(identity),
                         @store.legacy_power_key(identity), state)
      end
    end

    def retire_legacy_aliases(state)
      return if state.legacy_keys.blank?

      generation = @store.read_generation(state.canonical_id)
      return if generation.present? && generation.to_i != state.generation.to_i

      state.legacy_keys.each { |key| Rails.cache.delete(key) }
    end

    private

    def native?(raw)
      attributes = raw.with_indifferent_access
      attributes[:claim_generation].present? && attributes[:claim_token].present?
    end

    def identity_from_key(key)
      key = key.to_s
      prefix = ForemanHyperv::BootdiskTickets::BOOTDISK_TICKET_PREFIX
      scoped = "#{prefix}#{@store.scope}/"
      return key.delete_prefix(scoped) if key.start_with?(scoped)
      return key.delete_prefix(prefix) if key.start_with?(prefix)

      nil
    end

    def legacy_keys(canonical, vm_id, claim_id, raw)
      attributes = raw.with_indifferent_access
      [vm_id, canonical, claim_id, attributes[:raw_vm_id], attributes[:vm_id]].compact.uniq.flat_map do |identity|
        [@store.legacy_ticket_key(identity), @store.legacy_task_key(identity), @store.legacy_power_key(identity)]
      end
    end

    def legacy_keys_for_key(key, claim_id, canonical, vm_id, raw)
      if key != @store.legacy_ticket_key(canonical)
        generation = @store.read_generation(canonical)
        canonical_raw = Rails.cache.read(@store.legacy_ticket_key(canonical))
        token = @store.claim_token(raw)
        current = canonical_raw.is_a?(Hash) ? @store.claim_token(canonical_raw) : nil
        if generation.present? || (canonical_raw.present? && current != token)
          return [key, @store.legacy_task_key(claim_id), @store.legacy_power_key(claim_id)]
        end
      end
      legacy_keys(canonical, vm_id, claim_id, raw)
    end

    def write_alias(key, attributes)
      Rails.cache.write(key, attributes, expires_in: ForemanHyperv::BootdiskTickets::BOOTDISK_TICKET_TTL)
    end

    def write_migration_aliases(state, legacy)
      prefix = ForemanHyperv::BootdiskTickets::BOOTDISK_TICKET_PREFIX
      legacy.legacy_keys.select { |key| key.start_with?(prefix) }.each do |key|
        write_alias(key, state.attributes)
      end
    end

    def write_aliases(state, scoped, legacy, value)
      return unless @store.current_generation?(state)

      identity = state.claim_id
      Rails.cache.write(scoped.call(identity), value, expires_in: ForemanHyperv::BootdiskTickets::BOOTDISK_TICKET_TTL)
      Rails.cache.write(legacy.call(identity), value, expires_in: ForemanHyperv::BootdiskTickets::BOOTDISK_TICKET_TTL)
    end

    def identities(state)
      [state.claim_id, state.canonical_id, state.vm_id].compact.uniq
    end

    def retire_alias_set(ticket, task, power, state)
      raw = Rails.cache.read(ticket)
      return unless raw.is_a?(Hash) && alias_matches?(raw, state)

      [task, power, ticket].each do |key|
        break unless @store.current_generation?(state)

        Rails.cache.delete(key)
      end
    end

    def alias_matches?(raw, state)
      attributes = raw.with_indifferent_access
      attributes[:claim_generation].to_i == state.generation.to_i && @store.claim_token(attributes) == state.token
    end

    def delete_ticket(state)
      raw = Rails.cache.read(state.key)
      return false unless raw.is_a?(Hash)
      return false unless @store.claim_token(raw.with_indifferent_access) == state.token

      Rails.cache.delete(state.key)
      true
    end

    def copy_details(legacy, state)
      if legacy.task_id.present?
        @store.write_if_absent(state.task_key, legacy.task_id, ForemanHyperv::BootdiskTickets::BOOTDISK_TICKET_TTL)
        return false unless Rails.cache.read(state.task_key).to_s == legacy.task_id.to_s

        state.task_id = legacy.task_id
      end
      if legacy.power_requested
        @store.write_if_absent(state.power_key, true, ForemanHyperv::BootdiskTickets::BOOTDISK_TICKET_TTL)
        return false unless Rails.cache.read(state.power_key) == true

        state.power_requested = true
      end
      true
    end
  end
end
