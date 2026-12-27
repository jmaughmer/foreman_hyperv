# frozen_string_literal: true

require 'digest'
require 'securerandom'

module ForemanHyperv
  class CacheError < StandardError; end

  # Native generation-bound claims. Legacy records and compatibility aliases
  # belong to BootdiskLegacyClaimAdapter; task and power details stay lazy.
  class BootdiskClaimStore
    Claim = Struct.new(:canonical_id, :claim_id, :vm_id, :generation, :token, :token_id, :key,
                       :pointer_key, :active_key, :task_key, :power_key,
                       :attributes, :active, :legacy_keys, keyword_init: true) do
      def legacy? = generation.nil?
      def active? = active == true

      def task_id
        return @task_id if defined?(@task_id)

        @task_id = task_key && Rails.cache.read(task_key)
      end

      attr_writer :task_id

      def power_requested
        return @power_requested if defined?(@power_requested)

        @power_requested = power_key && Rails.cache.read(power_key)
      end

      attr_writer :power_requested
    end

    Retirement = Struct.new(:retired, :power, keyword_init: true)

    def initialize(compute_resource)
      @compute_resource = compute_resource
      @legacy = ForemanHyperv::BootdiskLegacyClaimAdapter.new(self)
    end

    delegate :migrate, to: :@legacy

    def create(canonical, vm_id, attributes, token)
      build_pending(canonical, vm_id, next_generation(canonical), attributes, token: token)
    end

    def activate(state)
      return unless state && !state.legacy?

      written = write_if_absent(state.active_key, state.token_id, BootdiskTickets::BOOTDISK_TICKET_TTL)
      return unless written || Rails.cache.read(state.active_key).to_s == state.token_id.to_s

      state.active = true
      state
    end

    def current(canonical, vm_id, active_only: false)
      generation = read_generation(canonical)
      return @legacy.current(canonical, vm_id, active_only: active_only) if generation.blank?
      raise CacheError, 'invalid generation counter' unless valid_generation?(generation)

      generation = generation.to_i
      pointer = Rails.cache.read(pointer_key(canonical, generation))
      raise CacheError, 'invalid generation pointer' unless pointer.is_a?(Hash)

      token_id = pointer.with_indifferent_access[:token].to_s
      raise CacheError, 'invalid generation token' if token_id.empty?

      key = token_ticket_key(canonical, token_id)
      raw = Rails.cache.read(key)
      return @legacy.current(canonical, vm_id, active_only: active_only) if raw.blank?
      raise CacheError, 'invalid claim ticket' unless native_compatibility?(raw)

      active = Rails.cache.read(active_key(canonical, generation, token_id)).to_s == token_id
      return if active_only && !active

      build_state(canonical, canonical, raw, key,
                  generation: generation, token_id: token_id, active: active)
    end

    def for_key(key, token = nil, vm_id: nil)
      key = key.to_s
      return exact_key_state(key, token, vm_id) if key.include?('/claim/')

      claim_id = extract_claim_id(key) || vm_id
      canonical = canonical_id(vm_id || claim_id)
      if token.present?
        exact = exact_token_state(canonical, claim_id, vm_id, token)
        return exact if exact
        return nil if read_generation(canonical).present? || read_generation(claim_id).present?
      end

      raw = read_alias_ticket(key, claim_id)
      if native_compatibility?(raw)
        alias_token = claim_token(raw)
        return alias_token.blank? ? nil : exact_token_state(canonical, claim_id, vm_id, alias_token)
      end

      @legacy.for_key(key, token, vm_id: vm_id)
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

    def current_generation?(state)
      generation = read_generation(state.canonical_id)
      generation.present? && generation.to_i == state.generation.to_i
    end

    def remember_task(state, task_id)
      written = write_if_absent(state.task_key, task_id, BootdiskTickets::BOOTDISK_TICKET_TTL)
      return false unless written || Rails.cache.read(state.task_key).to_s == task_id.to_s

      state.task_id = task_id
      @legacy.write_task_alias(state, task_id) if current_matches?(state)
      true
    end

    def defer_power(state)
      return :unsafe unless state&.active? && current_matches?(state, active: true)

      state = migrate(state) if state.legacy?
      return :unsafe unless state&.active? && current_matches?(state, active: true)

      written = write_if_absent(state.power_key, true, BootdiskTickets::BOOTDISK_TICKET_TTL)
      return :unsafe unless written || Rails.cache.read(state.power_key) == true
      return :unsafe unless current_matches?(state, active: true)

      state.power_requested = true
      @legacy.write_power_alias(state, true)
      true
    rescue StandardError
      :unsafe
    end

    def retire(state, consume_power: false)
      return unless state
      return @legacy.retire(state, consume_power: consume_power) if state.legacy?

      # Redis/Memcached delete answers a boolean, so read power before deleting.
      power = consume_power && state.power_key ? Rails.cache.read(state.power_key) : nil
      [state.key, state.active_key, state.task_key, state.power_key].compact.each do |key|
        Rails.cache.delete(key)
      end
      @legacy.retire_aliases(state)
      @legacy.retire_legacy_aliases(state)
      Retirement.new(retired: true, power: power)
    end

    def task_id_for(state)
      value = state.task_id
      return value if value.present?

      identities(state).each do |identity|
        [task_key(identity), legacy_task_key(identity)].each do |key|
          value = Rails.cache.read(key)
          next if value.blank?

          state.task_id = value
          return value
        end
      end
      nil
    end

    def scope = @compute_resource.id.to_s
    def ticket_key(identity) = "#{BootdiskTickets::BOOTDISK_TICKET_PREFIX}#{scope}/#{identity.to_s.downcase}"
    def legacy_ticket_key(identity) = "#{BootdiskTickets::BOOTDISK_TICKET_PREFIX}#{identity.to_s.downcase}"
    def task_key(identity) = "#{BootdiskTickets::BOOTDISK_TASK_PREFIX}#{scope}/#{identity.to_s.downcase}"
    def legacy_task_key(identity) = "#{BootdiskTickets::BOOTDISK_TASK_PREFIX}#{identity.to_s.downcase}"
    def power_key(identity) = "#{BootdiskTickets::BOOTDISK_POWER_PREFIX}#{scope}/#{identity.to_s.downcase}"
    def legacy_power_key(identity) = "#{BootdiskTickets::BOOTDISK_POWER_PREFIX}#{identity.to_s.downcase}"
    def attach_key(identity) = "#{BootdiskTickets::BOOTDISK_ATTACH_PREFIX}#{scope}/#{identity.to_s.downcase}"
    def legacy_attach_key(identity) = "#{BootdiskTickets::BOOTDISK_ATTACH_PREFIX}#{identity.to_s.downcase}"
    def alias_key(identity) = "#{BootdiskTickets::BOOTDISK_ALIAS_PREFIX}#{scope}/#{identity.to_s.downcase}"
    def generation_key(canonical) = "#{BootdiskTickets::BOOTDISK_GENERATION_PREFIX}#{scope}/#{canonical.to_s.downcase}"
    def pointer_key(canonical, generation) = "#{ticket_key(canonical)}/generation/#{generation}"
    def active_key(canonical, generation, token_id) = "#{pointer_key(canonical, generation)}/active/#{token_id}"
    def token_ticket_key(canonical, token_id) = "#{ticket_key(canonical)}/claim/#{token_id}"
    def token_task_key(canonical, token_id) = "#{task_key(canonical)}/claim/#{token_id}"
    def token_power_key(canonical, token_id) = "#{power_key(canonical)}/claim/#{token_id}"

    def canonical_id(vm_id)
      Rails.cache.read(alias_key(vm_id)).presence || vm_id
    rescue StandardError
      vm_id
    end

    def write_alias(vm_id, scvmm_id)
      Rails.cache.write(alias_key(vm_id), scvmm_id.to_s.downcase, expires_in: BootdiskTickets::BOOTDISK_TICKET_TTL)
    rescue StandardError => e
      log_warn("the boot disk identity alias for #{vm_id} could not be written (#{e.message})")
    end

    def record_attach_path(vm_id, path)
      Rails.cache.write(attach_key(vm_id), path, expires_in: BootdiskTickets::BOOTDISK_ATTACH_TTL)
    rescue StandardError => e
      log_warn("the boot disk attach path could not be recorded for #{vm_id} (#{e.message})")
    end

    def read_attach_path(vm_id)
      Rails.cache.read(attach_key(vm_id)) || Rails.cache.read(legacy_attach_key(vm_id))
    rescue StandardError
      nil
    end

    def digest(token) = Digest::SHA256.hexdigest(token.to_s)

    def claim_token(raw)
      attributes = raw.with_indifferent_access
      attributes[:claim_token].presence || attributes[:nonce]
    end

    def next_generation(canonical, initialize: false)
      key = generation_key(canonical)
      created = Rails.cache.write(key, 0, unless_exist: true, raw: true,
                                          expires_in: BootdiskTickets::BOOTDISK_GENERATION_TTL)
      return if initialize && !created

      generation = Rails.cache.increment(key, 1, expires_in: BootdiskTickets::BOOTDISK_GENERATION_TTL)
      return generation.to_i if valid_generation?(generation)

      raise CacheError, 'generation counter did not answer an integer'
    rescue CacheError
      raise
    rescue StandardError => e
      raise CacheError, "generation counter unavailable: #{e.message}"
    end

    def build_pending(canonical, vm_id, generation, attributes, options = {})
      return unless valid_generation?(generation)

      token = options[:token].presence || SecureRandom.hex(16)
      compatibility = options.fetch(:compatibility, true)
      token_id = digest(token)
      pointer = pointer_key(canonical, generation)
      key = token_ticket_key(canonical, token_id)
      pointer_written = Rails.cache.write(pointer, { token: token_id, state: 'pending' },
                                          unless_exist: true, expires_in: BootdiskTickets::BOOTDISK_GENERATION_TTL)
      return unless pointer_written

      attrs = attributes.with_indifferent_access.merge(claim_token: token, claim_generation: generation,
                                                       claim_resource_id: scope, claim_state: 'pending')
      ticket_written = Rails.cache.write(key, attrs, unless_exist: true,
                                                     expires_in: BootdiskTickets::BOOTDISK_TICKET_TTL)
      return unless ticket_written

      @legacy.write_compatibility_claim(canonical, vm_id, attrs) if compatibility
      build_state(canonical, canonical, attrs, key,
                  generation: generation, token_id: token_id, active: false)
    end

    def build_state(canonical, claim_id, raw, key, options = {})
      attributes = raw.with_indifferent_access
      generation = options[:generation] || attributes[:claim_generation]
      token = claim_token(attributes)
      token_id = options[:token_id] || (digest(token) if token.present?)
      unless valid_generation?(generation) && token_id.present?
        return @legacy.build_legacy_state(canonical, claim_id, raw, key, options)
      end

      Claim.new(canonical_id: canonical, claim_id: claim_id, vm_id: attributes[:vm_id] || claim_id,
                generation: generation.to_i, token: token, token_id: token_id, key: key,
                pointer_key: pointer_key(claim_id, generation), active_key: active_key(claim_id, generation, token_id),
                task_key: token_task_key(claim_id, token_id), power_key: token_power_key(claim_id, token_id),
                attributes: attributes, active: options[:active] == true, legacy_keys: options[:legacy_keys] || [])
    end

    def exact_token_state(canonical, claim_id, vm_id, token)
      return if token.blank?

      token_id = digest(token)
      [canonical, claim_id, vm_id].compact.uniq.each do |identity|
        key = token_ticket_key(identity, token_id)
        raw = Rails.cache.read(key)
        next unless native_compatibility?(raw)

        attributes = raw.with_indifferent_access
        next unless valid_generation?(attributes[:claim_generation])
        next unless digest(claim_token(attributes)) == token_id

        generation = attributes[:claim_generation].to_i
        active = Rails.cache.read(active_key(identity, generation, token_id)).to_s == token_id
        return build_state(canonical, identity, raw, key,
                           generation: generation, token_id: token_id, active: active)
      end
      nil
    end

    def native_compatibility?(raw)
      return false unless raw.is_a?(Hash)

      attributes = raw.with_indifferent_access
      return false if attributes[:claim_generation].blank? || attributes[:claim_token].blank?
      return false if attributes[:claim_resource_id].present? && attributes[:claim_resource_id].to_s != scope

      true
    end

    def write_if_absent(key, value, ttl)
      Rails.cache.write(key, value, unless_exist: true, expires_in: ttl)
    end

    def valid_generation?(generation)
      value = Integer(generation.to_s, exception: false)
      value&.positive? || false
    end

    def read_generation(canonical) = Rails.cache.read(generation_key(canonical), raw: true)

    private

    def read_alias_ticket(key, claim_id)
      raw = Rails.cache.read(ticket_key(claim_id)) if claim_id.present?
      return raw if raw.is_a?(Hash)

      Rails.cache.read(key)
    end

    def exact_key_state(key, token, vm_id)
      base, token_id = key.split('/claim/', 2)
      claim_id = extract_claim_id(base)
      raw = Rails.cache.read(key)
      return unless claim_id && token_id.present? && native_compatibility?(raw)

      attributes = raw.with_indifferent_access
      stored_token = claim_token(attributes)
      return if token.present? && digest(token) != token_id
      return if token.blank? && stored_token.present? && digest(stored_token) != token_id
      return unless valid_generation?(attributes[:claim_generation])

      canonical = canonical_id(vm_id || attributes[:vm_id] || claim_id)
      generation = attributes[:claim_generation].to_i
      active = Rails.cache.read(active_key(claim_id, generation, token_id)).to_s == token_id.to_s
      build_state(canonical, claim_id, raw, key,
                  generation: generation, token_id: token_id, active: active)
    end

    def extract_claim_id(key)
      prefix = "#{BootdiskTickets::BOOTDISK_TICKET_PREFIX}#{scope}/"
      return key.delete_prefix(prefix) if key.start_with?(prefix)

      if key.start_with?(BootdiskTickets::BOOTDISK_TICKET_PREFIX)
        return key.delete_prefix(BootdiskTickets::BOOTDISK_TICKET_PREFIX)
      end

      nil
    end

    def identities(state)
      [state.canonical_id, state.claim_id, state.vm_id].compact.uniq
    end

    def log_warn(message)
      safe = ForemanHyperv::Text.sanitize(message.to_s.lines.first.to_s)
      @compute_resource.send(:logger).warn "Hyperv #{@compute_resource.name}: #{safe}"
    end
  end
end
