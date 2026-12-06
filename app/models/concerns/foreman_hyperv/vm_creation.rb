# frozen_string_literal: true

module ForemanHyperv
  # The create machine's steps that are not the orchestration itself: the
  # UEFI security write, the failback ride after the proven role add, and the
  # rollback that un-builds a failed create.
  module VMCreation
    extend ActiveSupport::Concern

    private

    def apply_creation_security(vm, attr)
      return unless vm.generation == :UEFI

      vm.secure_boot_enabled = attr[:secure_boot_enabled]
      return unless Foreman::Cast.to_bool(attr[:tpm_enabled])

      security = vm.security
      security.change_key_protector :new
      security.tpm_enabled = true
      security.save
    end

    # Failback rides the role add's client and identity; an unproven add skips
    # here. The caller holds the add's answer, so a failback failure still
    # rolls the role back.
    def ride_failback_after_role(vm, service:, target:, auto_failback:)
      return unless auto_failback

      service.set_cluster_virtual_machine_role_auto_failback(
        id: vm.id, auto_failback: true, computer_name: target
      )
    end

    # Rollback detaches disks rather than deleting them; the folder delete is
    # decided only when no disk file still lives inside it.
    def rollback_failed_create(vm, created_vhds:, role_added:)
      return unless vm&.persisted?

      remove_cluster_role(vm) if role_added
      begin
        vm.stop(turn_off: true) if vm.state != :Off
      rescue StandardError => e
        # A stop that cannot run (or raises) must never mask the original
        # create error or skip the teardown below: the machine stays, the
        # disks and folder ride on.
        logger.warn "Rollback could not stop #{sanitize_text(vm.name)}: #{e.message}"
      end
      vm.hard_drives.each { |hdd| hdd.destroy(underlying: false) }
      # Only the VHDs this call created are deleted; any pre-existing disk
      # stays detach-only. A failed delete warns with the path and leaves the
      # teardown running — and its file stays OUT of the folder verdict's
      # exclusion list, because it still lives.
      deleted = created_vhds.filter_map { |vhd| vhd.path if destroy_created_vhd(vhd) }
      begin
        vm.destroy(underlying: rollback_folder_delete?(vm, exclude_paths: deleted))
      rescue Fog::Hyperv::Errors::UnsafeDeletion => e
        logger.warn "Keeping config folder of #{vm.name}: #{e.message}"
        vm.destroy(underlying: false)
      end
    end
  end
end
