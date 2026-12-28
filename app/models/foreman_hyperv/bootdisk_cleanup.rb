# frozen_string_literal: true

module ForemanHyperv
  # Removes the ISO that a boot disk transfer copied to a node. The image can hold build tokens,
  # so it must not outlive the machine.
  module BootdiskCleanup
    private

    # Written before the copy starts: a delete can overtake the transfer at any point.
    def note_bootdisk_file(vm_ids, path, node)
      vm_ids.map(&:to_s).uniq.each { |vm_id| bootdisk_ride.record_file(vm_id, path: path, node: node.to_s) }
    end

    # The machine is deleted: its claim ends first, so no new transfer can start behind the sweep.
    def discard_bootdisk(vm_id, server: nil)
      bootdisk_ride.abandon(vm_id)
      file = bootdisk_ride.read_file(vm_id)
      return if file.nil?

      bootdisk_ride.forget_file(vm_id) if sweep_bootdisk_file(file[:path], file[:node], server)
    end

    # A transfer that failed because its machine was deleted meanwhile. While the machine still
    # answers, the file stays: it may be mounted, and the delete sweeps it.
    def sweep_orphaned_bootdisk(vm_id, path, server)
      return unless bootdisk_find_machine(vm_id).nil?

      sweep_bootdisk_file(path, reading_node(server), server)
    rescue StandardError => e
      warn_bootdisk_left(path, e.message)
    end

    def sweep_bootdisk_file(path, node, server)
      node = reading_node(server).presence || node if server
      answers = bootdisk_file_client(node, server)
                .remove_files(targets: [bootdisk_file_target(path)], computer_name: node.presence)
      answer = Array(answers).first.to_h.with_indifferent_access
      return warn_bootdisk_left(path, answer[:error]) if answer[:error].present?

      logger.info "Hyperv #{name}: removed the boot disk #{ForemanHyperv::Text.sanitize(path)}" if answer[:removed]
      true
    rescue StandardError => e
      warn_bootdisk_left(path, e.message)
    end

    def bootdisk_file_client(node, server)
      return client_for_node(node) if scvmm_management? || (server.nil? && node.present? && cluster_endpoint?)

      server ? direct_bootdisk_node_client(server) : client
    end

    def bootdisk_file_target(path)
      { path: path, root: path.rpartition('\\').first }
    end

    # The recorded file is outside the storage roots when it lies in the folder of the machine.
    def bootdisk_sweep_targets(vm_id, roots, disk_name)
      targets = roots.to_a.map { |root| { path: bootdisk_host_path(root, disk_name), root: root } }
      path = bootdisk_ride.read_file(vm_id)&.dig(:path)
      return targets if path.nil? || !path.rpartition('\\').last.casecmp?(disk_name)
      return targets if targets.any? { |target| same_windows_path?(target[:path], path) }

      targets << bootdisk_file_target(path)
    end

    def warn_bootdisk_left(path, reason)
      logger.warn "Hyperv #{name}: the boot disk #{ForemanHyperv::Text.sanitize(path)} could not be removed " \
                  "(#{ForemanHyperv::Text.sanitize(reason.to_s)}); delete it by hand, it can hold build tokens"
      false
    end
  end
end
