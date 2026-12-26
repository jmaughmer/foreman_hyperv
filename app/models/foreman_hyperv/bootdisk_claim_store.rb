# frozen_string_literal: true

require 'digest'
require 'securerandom'

module ForemanHyperv
  CacheError = Class.new(StandardError) # rubocop:disable Style/EmptyClassDefinition

  # Generation/token-bound records; unsuffixed keys are compatibility aliases.
  # rubocop:disable Layout/EmptyLineAfterGuardClause, Metrics/ParameterLists
  class BootdiskClaimStore
    Claim = Struct.new(:canonical_id, :claim_id, :vm_id, :generation, :token, :token_id, :key,
                       :pointer_key, :active_key, :task_key, :power_key, :task_id, :power_requested,
                       :attributes, :active, :legacy_keys, keyword_init: true) do
      def legacy?
        generation.nil?
      end

      def active?
        active == true
      end
    end
    Retirement = Struct.new(:retired, :power, keyword_init: true)

    def initialize(compute_resource)
      @compute_resource = compute_resource
    end

    def create(canonical, vm_id, attributes, token)
      build_pending(canonical, vm_id, next_generation(canonical), attributes, token)
    end

    # Migration gets one exact generation only when no counter exists.
    def migrate(legacy)
      return nil unless legacy&.legacy?
      generation = next_generation(legacy.canonical_id, initialize: true)
      return nil unless generation
      state = build_pending(legacy.canonical_id, legacy.vm_id, generation, legacy.attributes, legacy.token,
                            compatibility: false)
      return nil unless state
      unless copy_legacy_task(state, legacy) && copy_legacy_power(state, legacy)
        retire(state)
        return nil
      end
      return nil unless activate(state)
      state.claim_id = legacy.claim_id
      state.legacy_keys = legacy.legacy_keys
      write_migration_aliases(state, legacy)
      state
    end

    def activate(state)
      return nil unless state && !state.legacy?
      written = write_if_absent(state.active_key, state.token_id, BootdiskTickets::BOOTDISK_TICKET_TTL)
      return nil unless written || Rails.cache.read(state.active_key).to_s == state.token_id.to_s
      state.active = true
      state
    end

    def current(canonical, vm_id, active_only: false)
      generation = Rails.cache.read(generation_key(canonical))
      return legacy_current(canonical, vm_id) if generation.blank?
      raise CacheError, 'invalid generation counter' unless valid_generation?(generation)
      generation = generation.to_i
      pointer = Rails.cache.read(pointer_key(canonical, generation))
      raise CacheError, 'invalid generation pointer' unless pointer.is_a?(Hash)
      token_id = pointer.with_indifferent_access[:token].to_s
      raise CacheError, 'invalid generation token' if token_id.empty?
      key = token_ticket_key(canonical, token_id)
      raw = Rails.cache.read(key)
      return legacy_current(canonical, vm_id) if raw.blank?
      active = Rails.cache.read(active_key(canonical, generation, token_id)).to_s == token_id
      return nil if active_only && !active
      build_state(canonical, canonical, raw, key, generation: generation, token_id: token_id, active: active)
    end

    def for_key(key, token = nil, vm_id: nil)
      key = key.to_s
      return exact_key_state(key, token, vm_id) if key.include?('/claim/')
      claim_id = key.delete_prefix(BootdiskTickets::BOOTDISK_TICKET_PREFIX).presence || vm_id
      canonical = canonical_id(vm_id || claim_id)
      if token.present?
        exact = exact_token_state(canonical, claim_id, vm_id, token)
        return exact if exact
        return nil if Rails.cache.read(generation_key(canonical)).present? ||
                      Rails.cache.read(generation_key(claim_id)).present?
      end
      raw = Rails.cache.read(key)
      return nil if raw.blank? || !raw.is_a?(Hash)
      attributes = raw.with_indifferent_access
      if attributes[:claim_generation].present?
        legacy_token = claim_token(attributes)
        return legacy_token.blank? ? nil : for_key(key, legacy_token, vm_id: vm_id)
      end
      return nil if token.present? && claim_token(attributes) != token
      build_legacy_state(canonical, claim_id, raw, key, legacy_keys: legacy_keys_for(key, claim_id, canonical, vm_id))
    end

    def current_matches?(state, active: true)
      return false unless state
      current_state = current(state.canonical_id, state.vm_id, active_only: active)
      return false unless current_state
      return false if state.legacy? != current_state.legacy?
      return false if !state.legacy? && state.generation.to_i != current_state.generation.to_i
      state.token_id == current_state.token_id && state.key == current_state.key
    rescue StandardError
      false
    end

    def remember_task(state, task_id)
      return true if state.task_id.present?
      written = write_if_absent(state.task_key, task_id, BootdiskTickets::BOOTDISK_TICKET_TTL)
      return false unless written || Rails.cache.read(state.task_key).to_s == task_id.to_s
      state.task_id = task_id
      write_alias_if_current(state, task_key(state.claim_id), task_id)
      true
    end

    def defer_power(state)
      return :unsafe unless state&.active? && current_matches?(state, active: true)
      state = migrate(state) if state.legacy?
      return :unsafe unless state && current_matches?(state, active: true)
      written = write_if_absent(state.power_key, true, BootdiskTickets::BOOTDISK_TICKET_TTL)
      return :unsafe unless written || Rails.cache.read(state.power_key) == true
      return :unsafe unless current_matches?(state, active: true)
      state.power_requested = true
      write_alias_if_current(state, power_key(state.claim_id), true)
      true
    rescue StandardError
      :unsafe
    end

    def retire(state, consume_power: false)
      return nil unless state
      return retire_legacy(state, consume_power: consume_power) if state.legacy?
      Rails.cache.delete(state.key)
      Rails.cache.delete(state.active_key)
      Rails.cache.delete(state.task_key)
      power = Rails.cache.delete(state.power_key)
      retire_compatibility_aliases(state)
      retire_legacy_aliases(state)
      Retirement.new(retired: true, power: consume_power ? power : nil)
    end

    private

    def exact_key_state(key, token, vm_id)
      base, token_id = key.split('/claim/', 2)
      return nil unless base.start_with?(BootdiskTickets::BOOTDISK_TICKET_PREFIX) && token_id.present?
      claim_id = base.delete_prefix(BootdiskTickets::BOOTDISK_TICKET_PREFIX)
      raw = Rails.cache.read(key)
      return nil if raw.blank? || !raw.is_a?(Hash)
      attributes = raw.with_indifferent_access
      return nil if token.present? && digest(token) != token_id
      return nil if token.blank? && claim_token(attributes).present? && digest(claim_token(attributes)) != token_id
      generation = attributes[:claim_generation]
      return nil unless valid_generation?(generation)
      canonical = canonical_id(vm_id || attributes[:vm_id] || claim_id)
      active = Rails.cache.read(active_key(canonical, generation, token_id)).to_s == token_id.to_s
      build_state(canonical, claim_id, raw, key, generation: generation.to_i, token_id: token_id, active: active)
    end

    def exact_token_state(canonical, claim_id, vm_id, token)
      token_id = digest(token)
      [canonical, claim_id, vm_id].compact.uniq.each do |identity|
        key = token_ticket_key(identity, token_id)
        raw = Rails.cache.read(key)
        next if raw.blank? || !raw.is_a?(Hash)
        attributes = raw.with_indifferent_access
        generation = attributes[:claim_generation]
        next unless valid_generation?(generation)
        active = Rails.cache.read(active_key(identity, generation, token_id)).to_s == token_id.to_s
        return build_state(canonical_id(vm_id || attributes[:vm_id] || identity), identity, raw, key,
                           generation: generation.to_i, token_id: token_id, active: active)
      end
      nil
    end

    def build_pending(canonical, vm_id, generation, attributes, token, compatibility: true)
      token = token.presence || SecureRandom.hex(16)
      token_id = digest(token)
      pointer = pointer_key(canonical, generation)
      key = token_ticket_key(canonical, token_id)
      pointer_written = Rails.cache.write(pointer, { token: token_id, state: 'pending' }, unless_exist: true,
                                         expires_in: BootdiskTickets::BOOTDISK_GENERATION_TTL)
      return nil unless pointer_written
      attrs = attributes.with_indifferent_access.merge(claim_token: token, claim_generation: generation,
                                                       claim_state: 'pending')
      ticket_written = Rails.cache.write(key, attrs, unless_exist: true,
                                         expires_in: BootdiskTickets::BOOTDISK_TICKET_TTL)
      return nil unless ticket_written
      write_compatibility_claim(canonical, vm_id, attrs) if compatibility
      build_state(canonical, canonical, attrs, key, generation: generation, token_id: token_id, active: false)
    end

    def build_state(canonical, claim_id, raw, key, generation: nil, token_id: nil, active: false)
      attributes = raw.with_indifferent_access
      generation ||= attributes[:claim_generation]&.to_i
      token = claim_token(attributes)
      token_id ||= digest(token) if token.present?
      return build_legacy_state(canonical, claim_id, raw, key) unless generation && token_id.present?
      Claim.new(canonical_id: canonical, claim_id: claim_id, vm_id: attributes[:vm_id] || claim_id,
                generation: generation.to_i, token: token, token_id: token_id, key: key,
                pointer_key: pointer_key(claim_id, generation), active_key: active_key(claim_id, generation, token_id),
                task_key: token_task_key(claim_id, token_id), power_key: token_power_key(claim_id, token_id),
                task_id: Rails.cache.read(token_task_key(claim_id, token_id)),
                power_requested: Rails.cache.read(token_power_key(claim_id, token_id)),
                attributes: attributes, active: active, legacy_keys: [])
    end

    def build_legacy_state(canonical, claim_id, raw, key, legacy_keys: nil)
      attributes = raw.with_indifferent_access
      token = claim_token(attributes)
      Claim.new(canonical_id: canonical, claim_id: claim_id, vm_id: attributes[:vm_id] || claim_id,
                token: token, token_id: token.present? ? digest(token) : nil, key: key,
                task_key: task_key(claim_id), power_key: power_key(claim_id),
                task_id: Rails.cache.read(task_key(claim_id)), power_requested: Rails.cache.read(power_key(claim_id)),
                attributes: attributes, active: true, legacy_keys: legacy_keys || [key, task_key(claim_id), power_key(claim_id)])
    end

    def legacy_current(canonical, vm_id)
      claim_id = canonical
      raw = Rails.cache.read(ticket_key(canonical))
      if raw.blank? && canonical != vm_id
        claim_id = vm_id
        raw = Rails.cache.read(ticket_key(vm_id))
      end
      return nil if raw.blank? || !raw.is_a?(Hash)
      raise CacheError, 'exact claim has no generation counter' if raw.with_indifferent_access[:claim_generation].present?

      key = ticket_key(claim_id)
      build_legacy_state(canonical, claim_id, raw, key,
                         legacy_keys: legacy_identity_keys(vm_id, canonical, claim_id, raw))
    end

    def legacy_identity_keys(vm_id, canonical, claim_id, raw)
      attributes = raw.with_indifferent_access
      [vm_id, canonical, claim_id, attributes[:raw_vm_id], attributes[:vm_id]].compact.uniq.flat_map do |identity|
        [ticket_key(identity), task_key(identity), power_key(identity)]
      end
    end

    def legacy_keys_for(key, claim_id, canonical, vm_id)
      if key != ticket_key(canonical)
        generation = Rails.cache.read(generation_key(canonical))
        canonical_raw = Rails.cache.read(ticket_key(canonical))
        token = claim_token(Rails.cache.read(key))
        current = canonical_raw.is_a?(Hash) ? claim_token(canonical_raw) : nil
        if generation.present? || (canonical_raw.present? && current != token)
          return [key, task_key(claim_id), power_key(claim_id)]
        end
      end
      legacy_identity_keys(vm_id, canonical, claim_id, Rails.cache.read(key))
    end

    def copy_legacy_task(state, legacy)
      return true if legacy.task_id.blank?
      write_if_absent(state.task_key, legacy.task_id, BootdiskTickets::BOOTDISK_TICKET_TTL)
      return false unless Rails.cache.read(state.task_key).to_s == legacy.task_id.to_s
      state.task_id = legacy.task_id
      true
    end

    def copy_legacy_power(state, legacy)
      return true unless legacy.power_requested
      write_if_absent(state.power_key, true, BootdiskTickets::BOOTDISK_TICKET_TTL)
      return false unless Rails.cache.read(state.power_key) == true
      state.power_requested = true
      true
    end

    def retire_legacy(state, consume_power: false)
      power = nil
      (state.legacy_keys || [state.key, state.task_key, state.power_key]).each do |key|
        value = Rails.cache.delete(key)
        power = value if consume_power && key == state.power_key
      end
      Retirement.new(retired: true, power: power)
    end

    def next_generation(canonical, initialize: false)
      key = generation_key(canonical)
      created = Rails.cache.write(key, 0, unless_exist: true, expires_in: BootdiskTickets::BOOTDISK_GENERATION_TTL)
      return nil if initialize && !created
      generation = Rails.cache.increment(key, 1, expires_in: BootdiskTickets::BOOTDISK_GENERATION_TTL)
      return generation.to_i if valid_generation?(generation)
      raise CacheError, 'generation counter did not answer an integer'
    rescue CacheError
      raise
    rescue StandardError => e
      raise CacheError, "generation counter unavailable: #{e.message}"
    end

    def valid_generation?(generation)
      value = Integer(generation.to_s, exception: false)
      value&.positive? || false
    end

    def write_if_absent(key, value, ttl)
      Rails.cache.write(key, value, unless_exist: true, expires_in: ttl)
    end

    def write_compatibility_claim(canonical, vm_id, attributes)
      [canonical, vm_id].compact.uniq.each do |identity|
        Rails.cache.delete(task_key(identity))
        Rails.cache.delete(power_key(identity))
        Rails.cache.delete(ticket_key(identity)) unless identity == canonical
      end
      Rails.cache.write(ticket_key(canonical), attributes, expires_in: BootdiskTickets::BOOTDISK_TICKET_TTL)
    end

    def write_migration_aliases(state, legacy)
      legacy.legacy_keys.select { |key| key.start_with?(BootdiskTickets::BOOTDISK_TICKET_PREFIX) }.each do |key|
        Rails.cache.write(key, state.attributes, expires_in: BootdiskTickets::BOOTDISK_TICKET_TTL)
      end
    end

    def write_alias_if_current(state, key, value)
      Rails.cache.write(key, value, expires_in: BootdiskTickets::BOOTDISK_TICKET_TTL) if current_matches?(state, active: true)
    end

    def retire_compatibility_aliases(state)
      return unless current_generation?(state)
      [state.claim_id, state.canonical_id, state.vm_id].compact.uniq.each do |identity|
        ticket = ticket_key(identity)
        raw = Rails.cache.read(ticket)
        next unless raw.is_a?(Hash)
        attributes = raw.with_indifferent_access
        next unless attributes[:claim_generation].to_i == state.generation.to_i && claim_token(attributes).to_s == state.token.to_s
        [task_key(identity), power_key(identity), ticket].each do |key|
          break unless current_generation?(state)
          Rails.cache.delete(key)
        end
      end
    end

    def current_generation?(state)
      generation = Rails.cache.read(generation_key(state.canonical_id))
      generation.present? && generation.to_i == state.generation.to_i
    end

    def retire_legacy_aliases(state)
      return if state.legacy_keys.blank?
      generation = Rails.cache.read(generation_key(state.canonical_id))
      return if generation.present? && generation.to_i != state.generation.to_i
      state.legacy_keys.each { |key| Rails.cache.delete(key) }
    end

    def canonical_id(vm_id)
      @compute_resource.send(:canonical_bootdisk_id, vm_id)
    rescue StandardError
      vm_id
    end

    def generation_key(canonical)
      "#{BootdiskTickets::BOOTDISK_GENERATION_PREFIX}#{canonical.to_s.downcase}"
    end

    def pointer_key(canonical, generation)
      "#{ticket_key(canonical)}/generation/#{generation}"
    end

    def active_key(canonical, generation, token_id)
      "#{pointer_key(canonical, generation)}/active/#{token_id}"
    end

    def token_ticket_key(canonical, token_id)
      "#{ticket_key(canonical)}/claim/#{token_id}"
    end

    def token_task_key(canonical, token_id)
      "#{task_key(canonical)}/claim/#{token_id}"
    end

    def token_power_key(canonical, token_id)
      "#{power_key(canonical)}/claim/#{token_id}"
    end

    def ticket_key(canonical)
      @compute_resource.send(:bootdisk_ticket_key, canonical)
    end

    def task_key(canonical)
      @compute_resource.send(:bootdisk_task_key, canonical)
    end

    def power_key(canonical)
      @compute_resource.send(:bootdisk_power_key, canonical)
    end

    def digest(token)
      Digest::SHA256.hexdigest(token.to_s)
    end

    def claim_token(raw)
      attributes = raw.with_indifferent_access
      attributes[:claim_token].presence || attributes[:nonce]
    end
  end
end
