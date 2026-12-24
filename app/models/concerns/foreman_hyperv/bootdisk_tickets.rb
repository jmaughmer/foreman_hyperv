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
    # Maps a reconciled Hyper-V VMId back to the SCVMM id that keys its bootdisk ticket.
    BOOTDISK_ALIAS_PREFIX = 'foreman_hyperv/bootdisk_alias/'
    BOOTDISK_TICKET_TTL = 4.hours
    BOOTDISK_ATTACH_TTL = 7.days

    def bootdisk_ride
      @bootdisk_ride ||= ForemanHyperv::BootdiskRide.new(self)
    end

    # A claim is honored only while its task can still act on it; a claim whose
    # task stopped or paused is retired on sight.
    def live_bootdisk_ticket(vm_id)
      bootdisk_ride.active?(vm_id)
    end

    # The host was rolled back while its boot disk was still being copied: the task must not
    # attach or start anything. Public because the host's rollback calls it.
    def abandon_bootdisk_ride!(uuid)
      bootdisk_ride.abandon(uuid)
    end

    # Reads the real VM (not the stand-in) and refuses if missing or running.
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

    private

    def bootdisk_ticket_payload(vm_id, staged, target:, root:, node:)
      { vm_id: vm_id, url: staged.url, nonce: staged.nonce, sha256: staged.sha256,
        bytes: staged.bytes, target: target, root: root, node: node }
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
    # retry. The alias is a durable identity fact (VMId → create-time id), not
    # part of the claim: a later rebuild still resolves through it, so it
    # stays until its own expiry.
    def release_bootdisk_claim(vm_id, canonical_id: nil)
      canonical = canonical_id || canonical_bootdisk_id(vm_id)
      [vm_id, canonical].uniq.each do |identity|
        [bootdisk_ticket_key(identity), bootdisk_power_key(identity), bootdisk_task_key(identity)].each do |key|
          Rails.cache.delete(key)
        end
      end
    end

    # Retire a ride whose machine is gone or whose task cannot finish: the
    # staged bytes, the claim and the deferred power mark all go.
    def abandon_bootdisk_ride(vm_id)
      bootdisk_ride.abandon(vm_id)
    end

    def bootdisk_ticket(vm_id)
      Rails.cache.read(bootdisk_ticket_key(vm_id))
    end
  end
end
