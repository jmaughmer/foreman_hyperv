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

    # The failed create comes down in ONE fused shell: the role (when one was
    # added), the stop, the unregister and this call's own disk files. The
    # folder verdict is the script's own: a disk file that could not be proved
    # safe keeps the folder with it, and a clean rollback removes the folder
    # too — the same decision the read-then-delete rollback made, made on the
    # host's own state. A rollback that cannot finish warns — it must never
    # mask the create error.
    def rollback_failed_create(vm, created_vhd_paths:, role_added:)
      return unless vm&.persisted?

      vm.teardown(delete_vhd_paths: created_vhd_paths, underlying: true, remove_cluster_role: role_added)
    rescue StandardError => e
      logger.warn "The rollback teardown of #{sanitize_text(vm.name)} could not finish: #{e.class}"
    end
  end
end
