# frozen_string_literal: true

module ForemanHyperv
  # Coordinates one asynchronous boot-disk transfer through generation-bound
  # claim state. Exact keys fence every authoritative read, write, and retirement.
  class BootdiskRide
    delegate :ticket_key, :power_key, :task_key, :attach_key, :alias_key,
             :canonical_id, :write_alias, :record_attach_path, :read_attach_path, to: :@claims

    def initialize(compute_resource)
      @compute_resource = compute_resource
      @claims = ForemanHyperv::BootdiskClaimStore.new(compute_resource)
    end

    def claim(vm_id, attributes)
      canonical = canonical_id(vm_id)
      ticket_attributes = (attributes || {}).with_indifferent_access
      token = ticket_attributes[:claim_token].presence || SecureRandom.hex(16)
      ticket_attributes[:claim_token] = token
      state = @claims.create(canonical, vm_id, ticket_attributes, token)
      raise claim_unavailable unless state

      activated = @claims.activate(state)
      unless activated && @claims.current_matches?(activated, active: true)
        retire_safely(state)
        raise claim_unavailable
      end

      task = dispatch(compatibility_key(activated.claim_id), token)
      unless task
        retirement = @claims.retire(activated)
        current = @claims.current(canonical, vm_id)
        raise claim_unavailable if !retirement || current

        return nil
      end

      current = @claims.current(canonical, vm_id, active_only: true)
      if current && !@claims.current_matches?(activated, active: true)
        @claims.retire(activated)
        raise claim_unavailable
      end
      if current
        remembered = remember_task(activated, task)
        unless @claims.current_matches?(activated, active: true)
          @claims.retire(activated)
          raise claim_unavailable
        end
        activated.task_id = task.id if remembered && task.respond_to?(:id) && task.id.present?
      end

      ticket_from(activated)
    rescue ForemanHyperv::OperationRefused
      raise
    rescue StandardError => e
      retire_safely(state) if state
      warn_log('the boot disk claim could not be established; the pull was not dispatched', e, vm_id: vm_id)
      raise claim_unavailable
    end

    # rubocop:disable-next Style/ReturnNilInPredicateMethodDefinition -- returns RideTicket or nil by contract
    def active?(vm_id)
      canonical = canonical_id(vm_id)
      state = @claims.current(canonical, vm_id, active_only: true)
      return nil unless state&.active?

      seen = []
      loop do
        generation = [state.generation, state.token_id, state.key]
        return nil if seen.include?(generation)

        seen << generation
        task_id = @claims.task_id_for(state)
        return ticket_from(state) if task_id.blank? || !defined?(ForemanTasks::Task)

        task = ForemanTasks::Task.find_by(id: task_id)
        return ticket_from(state) if task && %w[stopped paused].exclude?(task.state)

        abandon_state(state)
        state = @claims.current(canonical, vm_id, active_only: true)
        return nil unless state&.active?
      end
    rescue StandardError => e
      warn_log('the boot disk claim could not be read; it is not treated as live', e, vm_id: vm_id)
      nil
    end

    def defer_power(vm_id)
      state = @claims.current(canonical_id(vm_id), vm_id)
      return false unless state

      @claims.defer_power(state)
    rescue StandardError
      :unsafe
    end

    def finish(ticket_key, claim_token = nil)
      original = @claims.for_key(ticket_key, claim_token)
      state = original
      owned = false
      retired = false
      begin
        raise claim_unavailable unless state
        raise claim_unavailable unless @claims.current_matches?(original, active: true)

        state = @claims.migrate(state) if state.legacy?
        raise claim_unavailable unless state && @claims.current_matches?(state, active: true)
        raise claim_unavailable unless token_matches?(claim_token, claim_token_for(state))

        owned = true
        claimed = ticket_from(state)
        result = yield(claimed)
        retirement = @claims.retire(state, consume_power: true)
        retired = retirement&.retired
        claimed.power_requested = retirement.power if retired
        result
      ensure
        cleanup_finish(state, original, owned: owned, retired: retired)
      end
    end

    def abandon(vm_id_or_ticket)
      explicit = vm_id_or_ticket.is_a?(ForemanHyperv::RideTicket) || vm_id_or_ticket.is_a?(Hash)
      state = explicit ? state_for(vm_id_or_ticket) : @claims.current(canonical_id(vm_id_or_ticket), vm_id_or_ticket)
      return true unless state

      original = state
      unless @claims.current_matches?(original, active: false)
        retire_safely(original)
        discard_staged(original)
        return false
      end
      state = @claims.migrate(state) if state.legacy?
      unless state && @claims.current_matches?(state, active: false)
        retire_safely(state) if state
        retire_safely(original) if original.legacy? && !state
        discard_staged(original)
        return false
      end

      retirement = @claims.retire(state)
      discard_staged(state) if explicit || retirement&.retired
      retirement&.retired ? true : false
    rescue StandardError => e
      warn_log('retiring the boot disk ride failed', e)
      false
    end

    def machine_proxy(uuid)
      ForemanHyperv::BootdiskRideMachine.new(@compute_resource, uuid) if @compute_resource.live_bootdisk_ticket(uuid)
    end

    private

    def cleanup_finish(state, original, owned:, retired:)
      if owned
        unless retired
          retire_safely(state) if state
          retire_safely(original) if original&.legacy? && (!state || state.legacy?)
        end
        discard_staged(state)
      elsif original && !@claims.current_matches?(original, active: true)
        # Only a genuinely superseded claim may clean up its own retired records;
        # a rejected/mismatched caller must never touch the active claim or ISO.
        retire_safely(original)
        discard_staged(original)
      end
    end

    def state_for(value)
      if value.is_a?(ForemanHyperv::RideTicket)
        return @claims.for_key(value.key, claim_token_for(value), vm_id: value.vm_id)
      end

      attributes = value.with_indifferent_access
      vm_id = attributes[:vm_id]
      claim_id = attributes[:claim_id].presence || vm_id || canonical_id(vm_id)
      key = attributes[:key].presence || compatibility_key(claim_id)
      @claims.for_key(key, claim_token(attributes), vm_id: vm_id)
    end

    def abandon_state(state)
      original = state
      state = @claims.migrate(state) if state.legacy?
      unless state
        return false unless @claims.current_matches?(original, active: false)

        @claims.retire(original)
        discard_staged(original)
        return true
      end

      @claims.retire(state)
      discard_staged(state)
      true
    end

    def compatibility_key(identity)
      "#{BootdiskTickets::BOOTDISK_TICKET_PREFIX}#{identity.to_s.downcase}"
    end

    def ticket_from(state)
      ForemanHyperv::RideTicket.new(
        key: compatibility_key(state.claim_id), vm_id: state.attributes[:vm_id] || state.canonical_id,
        canonical_id: state.canonical_id, attributes: state.attributes.with_indifferent_access,
        claim_id: state.claim_id, task_id: @claims.task_id_for(state)
      )
    end

    def remember_task(state, task)
      return true unless task.respond_to?(:id) && task.id.present?

      @claims.remember_task(state, task.id)
    rescue StandardError => e
      warn_log('the boot disk ride runs without a recorded task; its generation remains fenced', e, vm_id: state.vm_id)
      false
    end

    def dispatch(key, token)
      ForemanTasks.async_task(ForemanHyperv::BootdiskPull, @compute_resource.id, key, token)
    rescue StandardError => e
      warn_log('the boot disk transfer task could not start; the claim will be retired', e)
      nil
    end

    def retire_safely(state)
      @claims.retire(state)
    rescue StandardError => e
      warn_log('the boot disk claim could not be retired; its TTL will recover it', e, vm_id: state&.vm_id)
      nil
    end

    def discard_staged(ticket)
      return unless ticket

      raw = ticket.is_a?(ForemanHyperv::RideTicket) ? ticket.to_h : ticket.attributes
      nonce = raw.with_indifferent_access[:nonce].presence || claim_token_for(ticket)
      BootdiskTransfer.discard(nonce) if nonce.present?
    end

    def token_matches?(given, expected)
      return true if given.blank?
      return false unless given.is_a?(String) && expected.is_a?(String)
      return false unless given.bytesize == expected.bytesize

      ActiveSupport::SecurityUtils.secure_compare(given, expected)
    end

    def claim_token_for(ticket)
      return unless ticket
      return ticket.token if ticket.is_a?(ForemanHyperv::BootdiskClaimStore::Claim)

      claim_token(ticket)
    end

    def claim_token(raw)
      attributes = (raw.is_a?(ForemanHyperv::RideTicket) ? raw.to_h : raw).with_indifferent_access
      attributes[:claim_token].presence || attributes[:nonce]
    end

    def claim_unavailable
      ForemanHyperv::OperationRefused.new(BootdiskProvisioning::BOOTDISK_CLAIM_GONE_REFUSAL)
    end

    def warn_log(message, error, vm_id: nil)
      safe_error = ForemanHyperv::Text.sanitize(error.message.to_s.lines.first.to_s)
      prefix = vm_id.present? ? " (#{ForemanHyperv::Text.sanitize(vm_id.to_s)})" : ''
      logger.warn "Hyperv #{@compute_resource.name}#{prefix}: #{message} (#{safe_error})"
    end

    def logger
      @compute_resource.send(:logger)
    end
  end
end
