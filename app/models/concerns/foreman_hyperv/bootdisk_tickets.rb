# frozen_string_literal: true

module ForemanHyperv
  # Key constants and the thin compute-resource compatibility seam. Claim
  # coordination lives in BootdiskRide and BootdiskClaimStore.
  module BootdiskTickets
    extend ActiveSupport::Concern

    BOOTDISK_TICKET_PREFIX = 'foreman_hyperv/bootdisk_pull/'
    BOOTDISK_POWER_PREFIX = 'foreman_hyperv/bootdisk_power/'
    BOOTDISK_TASK_PREFIX = 'foreman_hyperv/bootdisk_task/'
    BOOTDISK_ATTACH_PREFIX = 'foreman_hyperv/bootdisk_attach/'
    BOOTDISK_ALIAS_PREFIX = 'foreman_hyperv/bootdisk_alias/'
    BOOTDISK_GENERATION_PREFIX = 'foreman_hyperv/bootdisk_generation/'
    BOOTDISK_TICKET_TTL = 4.hours
    BOOTDISK_ATTACH_TTL = 7.days
    BOOTDISK_GENERATION_TTL = 7.days

    def bootdisk_ride
      @bootdisk_ride ||= ForemanHyperv::BootdiskRide.new(self)
    end

    def live_bootdisk_ticket(vm_id)
      bootdisk_ride.active?(vm_id)
    end

    def abandon_bootdisk_ride!(uuid)
      bootdisk_ride.abandon(uuid)
    end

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
      bootdisk_ride.ticket_key(vm_id)
    end

    def bootdisk_power_key(vm_id)
      bootdisk_ride.power_key(vm_id)
    end

    def bootdisk_task_key(vm_id)
      bootdisk_ride.task_key(vm_id)
    end

    def bootdisk_attach_key(vm_id)
      bootdisk_ride.attach_key(vm_id)
    end

    def bootdisk_alias_key(vm_id)
      bootdisk_ride.alias_key(vm_id)
    end

    def canonical_bootdisk_id(vm_id)
      bootdisk_ride.canonical_id(vm_id)
    end

    def write_bootdisk_alias(vm_id, scvmm_id)
      bootdisk_ride.write_alias(vm_id, scvmm_id)
    end

    def abandon_bootdisk_ride(vm_id)
      bootdisk_ride.abandon(vm_id)
    end
  end
end
