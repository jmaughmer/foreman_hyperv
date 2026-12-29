# frozen_string_literal: true

module ForemanHyperv
  # Coordinates one asynchronous boot-disk transfer through its claim.
  class BootdiskRide
    delegate :ticket_key, :power_key, :task_key, :attach_key, :alias_key,
             :canonical_id, :write_alias, :record_attach_path, :read_attach_path,
             :record_file, :read_file, :forget_file, to: :@claims

    def initialize(compute_resource)
      @compute_resource = compute_resource
      @claims = ForemanHyperv::BootdiskClaimStore.new(compute_resource)
    end

    def claim(vm_id, attributes)
      state = @claims.create(canonical_id(vm_id), attributes, SecureRandom.hex(16))
      raise claim_unavailable unless state

      unless @claims.current_matches?(state)
        retire_safely(state)
        raise claim_unavailable
      end

      task = dispatch(state)
      task ? remember_task(state, task) : @claims.retire(state)
      # No current claim means the task already finished, or never started.
      replacement = @claims.current(state.canonical_id, vm_id)
      if replacement && replacement.key != state.key
        retire_safely(state)
        raise claim_unavailable
      end

      ticket_from(state) if task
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
      seen = []
      while (state = @claims.current(canonical, vm_id))
        return nil if seen.include?(state.key)

        seen << state.key
        return ticket_from(state) if task_may_act?(state)

        release(state)
      end
    rescue StandardError => e
      warn_log('the boot disk claim could not be read; it is not treated as live', e, vm_id: vm_id)
      nil
    end

    def defer_power(vm_id)
      state = @claims.current(canonical_id(vm_id), vm_id)
      state ? @claims.defer_power(state) : false
    rescue StandardError
      :unsafe
    end

    # The ticket of a claim that is still current, or nil. It takes nothing.
    def claimed(ticket_key, claim_token)
      state = @claims.for_key(ticket_key, claim_token)
      ticket_from(state) if state && @claims.current_matches?(state)
    end

    def finish(ticket_key, claim_token)
      state = @claims.for_key(ticket_key, claim_token)
      raise claim_unavailable unless state

      begin
        raise claim_unavailable unless @claims.current_matches?(state)

        claimed = ticket_from(state)
        result = yield(claimed)
        claimed.power_requested = @claims.retire(state)
        result
      ensure
        release(state)
      end
    end

    def abandon(vm_id_or_ticket)
      state = if vm_id_or_ticket.is_a?(ForemanHyperv::RideTicket)
                @claims.for_key(vm_id_or_ticket.key, vm_id_or_ticket[:claim_token])
              else
                @claims.current(canonical_id(vm_id_or_ticket), vm_id_or_ticket)
              end
      return true unless state

      current = @claims.current_matches?(state)
      release(state)
      current
    rescue StandardError => e
      warn_log('retiring the boot disk ride failed', e)
      false
    end

    def machine_proxy(uuid)
      ForemanHyperv::BootdiskRideMachine.new(@compute_resource, uuid) if active?(uuid)
    end

    private

    # Touches only this claim's own records and ISO, never a replacement's.
    def release(state)
      retire_safely(state)
      nonce = state.attributes[:nonce]
      BootdiskTransfer.discard(nonce) if nonce.present?
    end

    def task_may_act?(state)
      return true if state.task_id.blank? || !defined?(ForemanTasks::Task)

      task = ForemanTasks::Task.find_by(id: state.task_id)
      task.present? && %w[stopped paused].exclude?(task.state)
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
      warn_log('the boot disk ride runs without a recorded task; its claim still stands', e, vm_id: state.vm_id)
      false
    end

    def dispatch(state)
      ForemanTasks.async_task(ForemanHyperv::BootdiskPull, @compute_resource.id,
                              ticket_key(state.claim_id), state.token)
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
