# frozen_string_literal: true

require 'digest'

module ForemanHyperv
  class CacheError < StandardError; end

  # Generation-bound claims, keyed by compute resource, identity and token
  # digest. The task id is read only when asked for.
  class BootdiskClaimStore
    Claim = Struct.new(:canonical_id, :claim_id, :vm_id, :generation, :token, :token_id, :key,
                       :pointer_key, :active_key, :task_key, :power_key,
                       :attributes, :active, keyword_init: true) do
      def active? = active == true

      def task_id
        return @task_id if defined?(@task_id)

        @task_id = task_key && Rails.cache.read(task_key)
      end

      attr_writer :task_id
    end

    Retirement = Struct.new(:retired, :power, keyword_init: true)

    def initialize(compute_resource)
      @compute_resource = compute_resource
    end

    def create(canonical, attributes, token)
      build_pending(canonical, next_generation(canonical), attributes, token)
    end

    def activate(state)
      return unless state

      written = write_if_absent(state.active_key, state.token_id, BootdiskTickets::BOOTDISK_TICKET_TTL)
      return unless written || Rails.cache.read(state.active_key).to_s == state.token_id.to_s

      state.active = true
      state
    end

    # The canonical identity answers first; a claim made under the raw id before
    # its alias was written answers only while the canonical one holds none.
    def current(canonical, vm_id, active_only: false)
      state = claim_under(canonical, canonical)
      state ||= claim_under(vm_id, canonical) unless same_identity?(vm_id, canonical)
      state if state && (!active_only || state.active?)
    end

    def for_key(key, token)
      claim_id = extract_claim_id(key.to_s)
      return if claim_id.blank? || token.blank?

      token_id = digest(token)
      raw = Rails.cache.read(token_ticket_key(claim_id, token_id))
      build_state(canonical_id(claim_id), claim_id, raw, token_id) if claim_record?(raw)
    end

    def current_matches?(state, active: true)
      return false unless state

      current_state = current(state.canonical_id, state.vm_id, active_only: active)
      return false unless current_state

      state.generation == current_state.generation && state.key == current_state.key
    rescue StandardError
      false
    end

    def remember_task(state, task_id)
      written = write_if_absent(state.task_key, task_id, BootdiskTickets::BOOTDISK_TICKET_TTL)
      return false unless written || Rails.cache.read(state.task_key).to_s == task_id.to_s

      state.task_id = task_id
      true
    end

    def defer_power(state)
      return :unsafe unless state&.active? && current_matches?(state, active: true)

      written = write_if_absent(state.power_key, true, BootdiskTickets::BOOTDISK_TICKET_TTL)
      return :unsafe unless written || Rails.cache.read(state.power_key) == true
      return :unsafe unless current_matches?(state, active: true)

      true
    rescue StandardError
      :unsafe
    end

    def retire(state, consume_power: false)
      return unless state

      superseded = superseded_by(state)
      # Redis/Memcached delete answers a boolean, so read power before deleting.
      power = consume_power ? Rails.cache.read(state.power_key) : nil
      delete_records(state)
      delete_records(superseded) if superseded
      Retirement.new(retired: true, power: power)
    end

    def scope = @compute_resource.id.to_s
    def ticket_key(identity) = "#{BootdiskTickets::BOOTDISK_TICKET_PREFIX}#{scope}/#{identity.to_s.downcase}"
    def task_key(identity) = "#{BootdiskTickets::BOOTDISK_TASK_PREFIX}#{scope}/#{identity.to_s.downcase}"
    def power_key(identity) = "#{BootdiskTickets::BOOTDISK_POWER_PREFIX}#{scope}/#{identity.to_s.downcase}"
    def attach_key(identity) = "#{BootdiskTickets::BOOTDISK_ATTACH_PREFIX}#{scope}/#{identity.to_s.downcase}"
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
      Rails.cache.read(attach_key(vm_id))
    rescue StandardError
      nil
    end

    def digest(token) = Digest::SHA256.hexdigest(token.to_s)

    def next_generation(canonical)
      key = generation_key(canonical)
      Rails.cache.write(key, 0, unless_exist: true, raw: true,
                                expires_in: BootdiskTickets::BOOTDISK_GENERATION_TTL)
      generation = Rails.cache.increment(key, 1, expires_in: BootdiskTickets::BOOTDISK_GENERATION_TTL)
      return generation.to_i if valid_generation?(generation)

      raise CacheError, 'generation counter did not answer an integer'
    rescue CacheError
      raise
    rescue StandardError => e
      raise CacheError, "generation counter unavailable: #{e.message}"
    end

    def build_pending(canonical, generation, attributes, token)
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

      build_state(canonical, canonical, attrs, token_id)
    end

    def build_state(canonical, claim_id, raw, token_id)
      attributes = raw.with_indifferent_access
      generation = attributes[:claim_generation].to_i
      marker = active_key(claim_id, generation, token_id)
      Claim.new(canonical_id: canonical, claim_id: claim_id, vm_id: attributes[:vm_id] || claim_id,
                generation: generation, token: attributes[:claim_token], token_id: token_id,
                key: token_ticket_key(claim_id, token_id),
                pointer_key: pointer_key(claim_id, generation), active_key: marker,
                task_key: token_task_key(claim_id, token_id), power_key: token_power_key(claim_id, token_id),
                attributes: attributes, active: Rails.cache.read(marker).to_s == token_id)
    end

    def claim_record?(raw)
      return false unless raw.is_a?(Hash)

      attributes = raw.with_indifferent_access
      valid_generation?(attributes[:claim_generation]) && attributes[:claim_token].present? &&
        attributes[:claim_resource_id].to_s == scope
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

    # The claim a single identity's generation pointer names, or nil once its ticket is gone.
    def claim_under(identity, canonical)
      generation = read_generation(identity)
      return if generation.blank?
      raise CacheError, 'invalid generation counter' unless valid_generation?(generation)

      pointer = Rails.cache.read(pointer_key(identity, generation.to_i))
      raise CacheError, 'invalid generation pointer' unless pointer.is_a?(Hash)

      token_id = pointer.with_indifferent_access[:token].to_s
      raise CacheError, 'invalid generation token' if token_id.empty?

      raw = Rails.cache.read(token_ticket_key(identity, token_id))
      return if raw.blank?
      raise CacheError, 'invalid claim ticket' unless claim_record?(raw)

      build_state(canonical, identity, raw, token_id)
    end

    # The raw-id claim a current canonical claim replaced. It leaves with its
    # replacement, or the raw-id fallback would bring it back.
    def superseded_by(state)
      return if same_identity?(state.vm_id, state.claim_id) || !same_identity?(state.claim_id, state.canonical_id)

      claim_under(state.vm_id, state.canonical_id) if current_matches?(state, active: false)
    end

    def delete_records(state)
      [state.key, state.active_key, state.task_key, state.power_key].each { |key| Rails.cache.delete(key) }
    end

    def same_identity?(one, other) = one.to_s.casecmp?(other.to_s)

    def extract_claim_id(key)
      prefix = ticket_key('')
      key.delete_prefix(prefix) if key.start_with?(prefix)
    end

    def log_warn(message)
      safe = ForemanHyperv::Text.sanitize(message.to_s.lines.first.to_s)
      @compute_resource.send(:logger).warn "Hyperv #{@compute_resource.name}: #{safe}"
    end
  end
end
