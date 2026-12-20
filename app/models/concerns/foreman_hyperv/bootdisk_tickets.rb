# frozen_string_literal: true

module ForemanHyperv
  # Who owns a running boot disk transfer: the cache ticket, its task id and the power-on it
  # holds back. The ISO steps are in BootdiskProvisioning.
  module BootdiskTickets
    extend ActiveSupport::Concern

    # A ticket names a running transfer. The power step writes its own key, because rewriting
    # the ticket could race its release. The attach key is per build: the eject looks for the
    # disk under the path it holds.
    BOOTDISK_TICKET_PREFIX = 'foreman_hyperv/bootdisk_pull/'
    BOOTDISK_POWER_PREFIX = 'foreman_hyperv/bootdisk_power/'
    BOOTDISK_TASK_PREFIX = 'foreman_hyperv/bootdisk_task/'
    BOOTDISK_ATTACH_PREFIX = 'foreman_hyperv/bootdisk_attach/'
    # The reconciled-identity alias: the ticket is keyed by the frozen
    # SCVMM id, but once the job wait reconciles the host, every later lookup
    # arrives under the materialized VMId — the alias names the ticket from
    # either identity.
    BOOTDISK_ALIAS_PREFIX = 'foreman_hyperv/bootdisk_alias/'
    BOOTDISK_TICKET_TTL = 4.hours
    BOOTDISK_ATTACH_TTL = 7.days

    # A claim is honored only while its task can still act on it; a claim whose
    # task stopped or paused is retired on sight.
    def live_bootdisk_ticket(vm_id)
      canonical = canonical_bootdisk_id(vm_id)
      raw = bootdisk_ticket(canonical)
      return nil if raw.blank?

      ticket = raw.with_indifferent_access
      task_id = Rails.cache.read(bootdisk_task_key(canonical))
      # A deployment without foreman-tasks has no vocabulary for task liveness:
      # the claim is all it has, and it rides as-is rather than die on a NameError.
      return ticket if task_id.blank? || !defined?(ForemanTasks::Task)

      task = ForemanTasks::Task.find_by(id: task_id)
      return ticket if task && %w[stopped paused].exclude?(task.state)

      abandon_bootdisk_ride(vm_id)
      nil
    end

    # The host was rolled back while its boot disk was still being copied: the task must not
    # attach or start anything. Public because the host's rollback calls it.
    def abandon_bootdisk_ride!(uuid)
      abandon_bootdisk_ride(uuid)
    end

    # The ride's machine gate: fog's own state read decides power (Set-VMDvdDrive
    # refuses a running machine) — the real read, never the
    # claim-backed stand-in. The row's computer_name names the node every
    # step dials through.
    def bootdisk_ride_check!(vm_id)
      server = bootdisk_find_machine(vm_id)
      unless server
        raise ForemanHyperv::OperationRefused.new(BootdiskProvisioning::BOOTDISK_NO_MACHINE_REFUSAL,
                                                  vm_id: sanitize_text(vm_id))
      end

      state = server.state
      if state != :Off
        raise ForemanHyperv::OperationRefused.new(BootdiskProvisioning::BOOTDISK_POWER_REFUSAL,
                                                  state: sanitize_text(state.inspect))
      end

      server
    end

    # The machine went away under a live claim: staged bytes, claim, power
    # mark and task id leave together, and the run refuses.
    def bootdisk_refuse_missing_machine!(ticket)
      ForemanHyperv::BootdiskTransfer.discard(ticket[:nonce])
      release_bootdisk_claim(ticket[:vm_id])
      raise ForemanHyperv::OperationRefused.new(BootdiskProvisioning::BOOTDISK_NO_MACHINE_REFUSAL,
                                                vm_id: sanitize_text(ticket[:vm_id]))
    end

    private

    # Past the configured megabyte threshold the multi-minute pull moves to an
    # async task, and the cache entry is the ride claim. A dispatch failure
    # answers false and the sync pull proceeds: async is an optimization, never
    # a new single point of failure.
    def bootdisk_ticket_async?(vm_id, staged, target:, root:, node:)
      limit = Setting[:hyperv_bootdisk_async_pull_mb].to_i
      return false if limit <= 0 || staged.bytes <= limit.megabytes

      key = bootdisk_ticket_key(vm_id)
      # A previous ride's power mark or task id must never speak for this one.
      Rails.cache.delete(bootdisk_power_key(vm_id))
      Rails.cache.delete(bootdisk_task_key(vm_id))
      Rails.cache.write(key, bootdisk_ticket_payload(vm_id, staged, target: target, root: root, node: node),
                        expires_in: BOOTDISK_TICKET_TTL)
      task = dispatch_bootdisk_task(key)
      return false unless task

      remember_bootdisk_task(vm_id, task)
      true
    end

    def bootdisk_ticket_payload(vm_id, staged, target:, root:, node:)
      { vm_id: vm_id, url: staged.url, nonce: staged.nonce, sha256: staged.sha256,
        bytes: staged.bytes, target: target, root: root, node: node }
    end

    # The dispatch rescue deletes the claim; recording the id happens outside
    # it — a cache error while recording must never delete the claim and start
    # an inline pull alongside the running task.
    def dispatch_bootdisk_task(key)
      ForemanTasks.async_task(ForemanHyperv::BootdiskPull, id, key)
    rescue StandardError => e
      Rails.cache.delete(key)
      logger.warn "Hyperv #{name}: the boot disk transfer task could not start (#{e.message}); the pull runs inline"
      nil
    end

    def bootdisk_ticket_key(vm_id)
      "#{BOOTDISK_TICKET_PREFIX}#{vm_id.to_s.downcase}"
    end

    def bootdisk_power_key(vm_id)
      "#{BOOTDISK_POWER_PREFIX}#{vm_id.to_s.downcase}"
    end

    def bootdisk_task_key(vm_id)
      "#{BOOTDISK_TASK_PREFIX}#{vm_id.to_s.downcase}"
    end

    def bootdisk_attach_key(vm_id)
      "#{BOOTDISK_ATTACH_PREFIX}#{vm_id.to_s.downcase}"
    end

    def bootdisk_alias_key(vm_id)
      "#{BOOTDISK_ALIAS_PREFIX}#{id}/#{vm_id.to_s.downcase}"
    end

    # The ticket's key for a machine id: the alias — written when the
    # reconciled VMId replaces the frozen SCVMM id — resolves first.
    def canonical_bootdisk_id(vm_id)
      alias_id = Rails.cache.read(bootdisk_alias_key(vm_id))
      alias_id.presence || vm_id
    end

    # Best effort: a cache that cannot write the alias loses the cross-identity
    # lookup, never the claim itself (the ticket stands under its frozen key).
    def write_bootdisk_alias(vm_id, scvmm_id)
      Rails.cache.write(bootdisk_alias_key(vm_id), scvmm_id.to_s.downcase,
                        expires_in: BOOTDISK_TICKET_TTL)
    rescue StandardError => e
      logger.warn "Hyperv #{name}: the boot disk identity alias for #{vm_id} could not be written (#{e.message})"
    end

    # The ticket, the held power-on and the task id go together; the power step runs again on a
    # retry. An alias may stay until it expires, which is harmless: it leads to no ticket.
    def release_bootdisk_claim(vm_id)
      canonical = canonical_bootdisk_id(vm_id)
      [bootdisk_ticket_key(canonical), bootdisk_power_key(canonical), bootdisk_task_key(canonical),
       bootdisk_alias_key(canonical), bootdisk_alias_key(vm_id)].uniq.each do |key|
        Rails.cache.delete(key)
      end
    end

    # Retire a ride whose machine is gone or whose task cannot finish: the
    # staged bytes, the claim and the deferred power mark all go.
    def abandon_bootdisk_ride(vm_id)
      canonical = canonical_bootdisk_id(vm_id)
      ticket = bootdisk_ticket(canonical)
      ForemanHyperv::BootdiskTransfer.discard(ticket.with_indifferent_access[:nonce]) if ticket.present?
      release_bootdisk_claim(canonical)
    rescue StandardError => e
      logger.warn "Hyperv #{name}: retiring the boot disk ride for #{vm_id} failed (#{e.message})"
    end

    # Best effort: without an id the claim still works, it just clears only at its TTL.
    def remember_bootdisk_task(vm_id, task)
      return unless task.respond_to?(:id) && task.id.present?

      Rails.cache.write(bootdisk_task_key(vm_id), task.id, expires_in: BOOTDISK_TICKET_TTL)
    rescue StandardError => e
      logger.warn "Hyperv #{name}: the boot disk ride for #{vm_id} runs without a recorded task " \
                  "(#{e.message}); a stalled ride then clears only at its TTL"
    end

    def bootdisk_ticket(vm_id)
      Rails.cache.read(bootdisk_ticket_key(vm_id))
    end
  end
end
