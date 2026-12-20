# frozen_string_literal: true

module ForemanHyperv
  # The create machine's follow-ups that are not the compound itself: the
  # failback ride after the proven role add, and the rollback that un-builds
  # a failed create.
  module VMCreation
    extend ActiveSupport::Concern

    private

    # Failback rides the role add's client and identity; an unproven add skips
    # here. The caller holds the add's answer, so a failback failure still
    # rolls the role back.
    def ride_failback_after_role(vm, service:, target:, auto_failback:)
      return unless auto_failback

      service.set_cluster_virtual_machine_role_auto_failback(
        id: vm.id, auto_failback: true, computer_name: target
      )
    end

    # Removes a failed create in one shell: the role, the machine, the disks of this call and
    # the folder. The script keeps the folder when a disk in it could not be proved safe. A
    # failed rollback only warns, so it never hides the create error.
    def rollback_failed_create(vm, created_vhd_paths:, role_added:)
      return unless vm&.persisted?

      vm.teardown(delete_vhd_paths: created_vhd_paths, underlying: true, remove_cluster_role: role_added)
    rescue StandardError => e
      logger.warn "The rollback teardown of #{sanitize_text(vm.name)} could not finish: #{e.class}"
    end
  end
end
