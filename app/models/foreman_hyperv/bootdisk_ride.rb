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
      state = @claims.create(canonical, ticket_attributes, token)
      raise claim_unavailable unless state

      activated = @claims.activate(state)
      unless activated && @claims.current_matches?(activated, active: true)
        retire_safely(state)
        raise claim_unavailable
      end

      task = dispatch(ticket_key(activated.claim_id), token)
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
        task_id = state.task_id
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

    def finish(ticket_key, claim_token)
      state = @claims.for_key(ticket_key, claim_token)
      owned = false
      retired = false
      begin
        raise claim_unavailable unless state && @claims.current_matches?(state, active: true)
        raise claim_unavailable unless token_matches?(claim_token, state.token)

        owned = true
        claimed = ticket_from(state)
        result = yield(claimed)
        retirement = @claims.retire(state, consume_power: true)
        retired = retirement&.retired
        claimed.power_requested = retirement.power if retired
        result
      ensure
        cleanup_finish(state, owned: owned, retired: retired)
      end
    end

    def abandon(vm_id_or_ticket)
      explicit = vm_id_or_ticket.is_a?(ForemanHyperv::RideTicket)
      state = if explicit
                @claims.for_key(vm_id_or_ticket.key, vm_id_or_ticket[:claim_token])
              else
                @claims.current(canonical_id(vm_id_or_ticket), vm_id_or_ticket)
              end
      return true unless state

      unless @claims.current_matches?(state, active: false)
        retire_safely(state)
        discard_staged(state)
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

    def cleanup_finish(state, owned:, retired:)
      return unless state

      # A superseded claim cleans up its own records; a refused caller must
      # never touch the active claim or its ISO.
      return if !owned && @claims.current_matches?(state, active: true)

      retire_safely(state) unless retired
      discard_staged(state)
    end

    def abandon_state(state)
      @claims.retire(state)
      discard_staged(state)
    end

    def ticket_from(state)
      ForemanHyperv::RideTicket.new(
        key: ticket_key(state.claim_id), vm_id: state.attributes[:vm_id] || state.canonical_id,
        canonical_id: state.canonical_id, attributes: state.attributes.with_indifferent_access,
        claim_id: state.claim_id, task_id: state.task_id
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

    def discard_staged(state)
      nonce = state.attributes[:nonce]
      BootdiskTransfer.discard(nonce) if nonce.present?
    end

    def token_matches?(given, expected)
      return false unless given.is_a?(String) && expected.is_a?(String)
      return false unless given.bytesize == expected.bytesize

      ActiveSupport::SecurityUtils.secure_compare(given, expected)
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
