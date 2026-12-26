# frozen_string_literal: true

# rubocop:disable Layout/EmptyLineAfterGuardClause, Style/ReturnNilInPredicateMethodDefinition

module ForemanHyperv
  # Coordinates one asynchronous boot-disk transfer through generation-bound
  # claim state. There is deliberately no custom claim lock: exact keys fence
  # every authoritative read, write, and retirement.
  class BootdiskRide
    def initialize(compute_resource)
      @compute_resource = compute_resource
      @claims = ForemanHyperv::BootdiskClaimStore.new(compute_resource)
    end

    def claim(vm_id, attributes)
      canonical = canonical_id(vm_id)
      ticket_attributes = (attributes || {}).with_indifferent_access
      token = claim_token(ticket_attributes) || SecureRandom.hex(16)
      ticket_attributes[:claim_token] = token
      state = @claims.create(canonical, vm_id, ticket_attributes, token)
      raise claim_unavailable unless state

      activated = @claims.activate(state)
      unless activated && @claims.current_matches?(activated, active: true)
        retire_safely(state)
        raise claim_unavailable
      end

      task = dispatch(compatibility_key(activated), token)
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
      logger.warn "Hyperv #{@compute_resource.name}: the boot disk claim could not be established " \
                  "(#{e.message}); the pull was not dispatched"
      raise claim_unavailable
    end

    def active?(vm_id)
      canonical = canonical_id(vm_id)
      state = @claims.current(canonical, vm_id, active_only: true)
      return nil unless state&.active?

      seen = []
      loop do
        generation = [state.generation, state.token_id, state.key]
        return nil if seen.include?(generation)

        seen << generation
        task_id = state.task_id
        return ticket_from(state) if task_id.blank? || !defined?(ForemanTasks::Task)

        task = ForemanTasks::Task.find_by(id: task_id)
        return ticket_from(state) if task && %w[stopped paused].exclude?(task.state)

        abandon_state(state)
        state = @claims.current(canonical, vm_id, active_only: true)
        return nil unless state&.active?
      end
    rescue StandardError => e
      logger.warn "Hyperv #{@compute_resource.name}: the boot disk claim could not be read " \
                  "(#{e.message}); it is not treated as live"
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
      retired = false
      begin
        raise ForemanHyperv::OperationRefused, BootdiskProvisioning::BOOTDISK_CLAIM_GONE_REFUSAL unless state

        unless @claims.current_matches?(original, active: true)
          raise ForemanHyperv::OperationRefused, BootdiskProvisioning::BOOTDISK_CLAIM_GONE_REFUSAL
        end
        state = @claims.migrate(state) if state.legacy?
        unless state && @claims.current_matches?(state, active: true)
          raise ForemanHyperv::OperationRefused, BootdiskProvisioning::BOOTDISK_CLAIM_GONE_REFUSAL
        end
        if claim_token.present? && claim_token != claim_token_for(state)
          raise ForemanHyperv::OperationRefused, BootdiskProvisioning::BOOTDISK_CLAIM_GONE_REFUSAL
        end

        claimed = ticket_from(state)
        result = yield(claimed)
        retirement = @claims.retire(state, consume_power: true)
        retired = retirement&.retired
        claimed.power_requested = retirement.power if retired
        result
      ensure
        unless retired
          retire_safely(state) if state
          retire_safely(original) if original&.legacy? && (!state || state.legacy?)
        end
        discard_claim_tokens(claim_token, claim_token_for(state) || claim_token_for(original))
      end
    end

    def abandon(vm_id_or_ticket)
      explicit = vm_id_or_ticket.is_a?(ForemanHyperv::RideTicket) || vm_id_or_ticket.is_a?(Hash)
      state = if explicit
                state_for(vm_id_or_ticket)
              else
                @claims.current(canonical_id(vm_id_or_ticket), vm_id_or_ticket)
              end
      return true unless state

      original = state
      unless @claims.current_matches?(original, active: false)
        retire_safely(original)
        discard_claim_tokens(claim_token_for(original)) if explicit
        return false
      end
      state = @claims.migrate(state) if state.legacy?
      unless state && @claims.current_matches?(state, active: false)
        retire_safely(state) if state
        retire_safely(original) if original.legacy? && !state
        discard_claim_tokens(claim_token_for(original)) if explicit
        return false
      end

      retirement = @claims.retire(state)
      discard_claim_tokens(claim_token_for(state)) if explicit || retirement&.retired
      retirement&.retired ? true : false
    rescue StandardError => e
      logger.warn "Hyperv #{@compute_resource.name}: retiring the boot disk ride failed (#{e.message})"
      false
    end

    private

    def state_for(value)
      if value.is_a?(ForemanHyperv::RideTicket)
        return @claims.for_key(value.key, claim_token_for(value), vm_id: value.vm_id)
      end

      attributes = value.with_indifferent_access
      vm_id = attributes[:vm_id]
      claim_id = attributes[:claim_id].presence || vm_id || canonical_id(vm_id)
      key = attributes[:key].presence || @compute_resource.send(:bootdisk_ticket_key, claim_id)
      @claims.for_key(key, claim_token(attributes), vm_id: vm_id)
    end

    def abandon_state(state)
      original = state
      state = @claims.migrate(state) if state.legacy?
      unless state
        return false unless @claims.current_matches?(original, active: false)

        @claims.retire(original)
        discard_claim_tokens(claim_token_for(original))
        return true
      end

      @claims.retire(state)
      discard_claim_tokens(claim_token_for(state))
      true
    end

    def compatibility_key(state)
      @compute_resource.send(:bootdisk_ticket_key, state.claim_id)
    end

    def ticket_from(state)
      ride_ticket(compatibility_key(state), state.canonical_id, state.attributes,
                  claim_id: state.claim_id, task_id: state.task_id)
    end

    def ride_ticket(key, canonical, raw, claim_id:, task_id: nil)
      attributes = raw.with_indifferent_access
      ForemanHyperv::RideTicket.new(key: key, vm_id: attributes[:vm_id] || canonical, canonical_id: canonical,
                                    attributes: attributes, claim_id: claim_id, task_id: task_id)
    end

    def remember_task(state, task)
      return true unless task.respond_to?(:id) && task.id.present?

      @claims.remember_task(state, task.id)
    rescue StandardError => e
      logger.warn "Hyperv #{@compute_resource.name}: the boot disk ride for #{state.vm_id} " \
                  "runs without a recorded task (#{e.message}); its generation remains fenced"
      false
    end

    def dispatch(key, token)
      ForemanTasks.async_task(ForemanHyperv::BootdiskPull, @compute_resource.id, key, token)
    rescue StandardError => e
      logger.warn "Hyperv #{@compute_resource.name}: the boot disk transfer task could not start " \
                  "(#{e.message}); the claim will be retired"
      nil
    end

    def retire_safely(state)
      @claims.retire(state)
    rescue StandardError => e
      logger.warn "Hyperv #{@compute_resource.name}: the boot disk claim could not be retired " \
                  "(#{e.message}); its TTL will recover it"
      nil
    end

    def discard_claim_tokens(*tokens)
      tokens.compact.uniq.each do |token|
        BootdiskTransfer.discard(token) if token.present?
      end
    end

    def claim_token_for(ticket)
      return unless ticket
      return ticket.token if ticket.is_a?(ForemanHyperv::BootdiskClaimStore::Claim)

      claim_token(ticket)
    end

    def claim_token(raw)
      attributes = raw.with_indifferent_access
      attributes[:claim_token].presence || attributes[:nonce]
    end

    def claim_unavailable
      ForemanHyperv::OperationRefused.new(BootdiskProvisioning::BOOTDISK_CLAIM_GONE_REFUSAL)
    end

    def canonical_id(vm_id)
      @compute_resource.send(:canonical_bootdisk_id, vm_id)
    rescue StandardError => e
      logger.warn "Hyperv #{@compute_resource.name}: the boot disk identity alias for #{vm_id} could not be read " \
                  "(#{e.message}); the raw claim key is used"
      vm_id
    end

    def logger
      @compute_resource.send(:logger)
    end
  end
end
# rubocop:enable Layout/EmptyLineAfterGuardClause, Style/ReturnNilInPredicateMethodDefinition
