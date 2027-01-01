# frozen_string_literal: true

module ForemanHyperv
  # Live migration and operator-controlled DVD media changes.
  module VMMigration
    def migrate_vm(uuid, destination_host:, path: nil)
      ForemanHyperv::InputValidation.validate_id!(uuid)
      if destination_host.blank?
        raise ForemanHyperv::OperationRefused, _('A destination host is required for migration.')
      end

      vm = find_vm_for_change(uuid)
      if vm.computer_name.to_s.casecmp?(destination_host.to_s)
        raise ForemanHyperv::OperationRefused, _('The virtual machine is already on that host.')
      end

      if scvmm_management?
        client.move_scvmm_vm(id: vm.id, destination_host: destination_host, path: path.presence,
                             scvmm_id: vm.try(:scvmm_id))
      else
        clustered = cluster_endpoint?
        client_for_node(vm.computer_name).move_vm(id: vm.id, destination_host: destination_host,
                                                  computer_name: vm.computer_name, clustered: clustered)
      end
      drop_cluster_route(uuid) if respond_to?(:drop_cluster_route, true)
      vm
    end

    def migration_target_hosts(vm)
      hosts = if scvmm_management?
                scvmm_hosts.map { |host| host[:name].to_s }
              else
                Array(cluster_node_names)
              end
      current = vm.computer_name.to_s
      hosts.map { |host| host.to_s.strip }
           .reject { |host| host.blank? || host.casecmp?(current) }
           .sort
    rescue StandardError
      []
    end

    def attach_vm_iso(uuid, iso_path)
      ForemanHyperv::InputValidation.validate_id!(uuid)
      path = iso_path.to_s
      raise ForemanHyperv::OperationRefused, _('An ISO path is required to attach DVD media.') if path.blank?
      unless path.match?(/\.iso\z/i) && path.exclude?('..') && path.exclude?('/') &&
             !path.match?(/[[:cntrl:]]/)
        raise ForemanHyperv::OperationRefused,
              _('The DVD ISO path must end in .iso and contain no traversal segments, ' \
                'forward slashes, or control characters.')
      end
      refuse_scvmm_dvd_change!

      vm = find_vm_for_change(uuid)
      node_client = client_for_node(vm.computer_name)
      set_vm_dvd_drive(node_client, vm, path)
      vm
    end

    def eject_vm_iso(uuid)
      ForemanHyperv::InputValidation.validate_id!(uuid)
      refuse_scvmm_dvd_change!

      vm = find_vm_for_change(uuid)
      node_client = client_for_node(vm.computer_name)
      eject_vm_dvd_drive(node_client, vm)
      vm
    end

    private

    def refuse_scvmm_dvd_change!
      return unless scvmm_management?

      raise ForemanHyperv::OperationRefused,
            _('DVD ISO media changes are supported in direct Hyper-V mode.')
    end

    # Current fog exposes the boot-disk operation; generic DVD clients may not.
    def set_vm_dvd_drive(node_client, vm, path)
      if node_client.respond_to?(:attach_vm_boot_dvd)
        return node_client.attach_vm_boot_dvd(vm_id: vm.id, path: path,
                                              computer_name: vm.computer_name)
      end

      key = dvd_vm_keyword(node_client, :set_vm_dvd_drive)
      node_client.set_vm_dvd_drive(key => vm.id, path: path, computer_name: vm.computer_name)
    end

    def eject_vm_dvd_drive(node_client, vm)
      unless dvd_eject_accepts_vm_id?(node_client)
        return node_client.eject_vm_dvd_drive(id: vm.id, computer_name: vm.computer_name)
      end

      node_client.eject_vm_dvd_drive(id: dvd_drive_identity(vm), vm_id: vm.id,
                                     computer_name: vm.computer_name)
    end

    def dvd_vm_keyword(node_client, method_name)
      parameters = node_client.method(method_name).parameters
      has_id = parameters.any? { |kind, name| %i[key keyreq].include?(kind) && name == :id }
      has_vm_id = parameters.any? { |_kind, name| name == :vm_id }
      has_id && !has_vm_id ? :id : :vm_id
    end

    def dvd_eject_accepts_vm_id?(node_client)
      node_client.method(:eject_vm_dvd_drive).parameters.any? { |_kind, name| name == :vm_id }
    end

    def dvd_drive_identity(vm)
      return vm.id unless vm.respond_to?(:dvd_drives)

      drive = Array(vm.dvd_drives).first
      return vm.id unless drive

      drive.respond_to?(:id) ? drive.id : drive[:id]
    end
  end
end
