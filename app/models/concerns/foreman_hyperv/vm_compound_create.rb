# frozen_string_literal: true

module ForemanHyperv
  # Creates a machine with one script. An error names the step and the machine id, so the
  # rollback does not guess. The cluster role is a separate call after it, because its proof
  # needs the final storage.
  module VMCompoundCreate
    # A switch is sent by its name, so an id that no listing knows is refused; leaving it out
    # would connect the adapter to the default switch.
    COMPOUND_SWITCH_REFUSAL =
      N_('Refusing to attach the virtual machine to the switch %{switch}: ' \
         'the switch listing that names the machine\'s network answers no ' \
         'switch with that id, and the compound create carries switches by ' \
         'the name the nodes share, never by a GUID. Nothing was asked of ' \
         'the host and nothing was created.')

    protected

    # Sends the create and reads the answer. FOG_ERROR rolls back by the id in it and raises the
    # error of the step; otherwise the machine model is returned.
    # rubocop:disable-next Metrics/ParameterLists
    def create_machine_compound(attr, build_client:, computer:, config_root:, start:, created_disk_rows:)
      interfaces = compound_interface_rows(attr)
      macs = preassign_static_macs(interfaces, build_client, attr[:name])
      # An adapter without an address in advance gets one while the machine is off.
      start_later = start && macs.any?(&:nil?)
      dynamic_memory = Foreman::Cast.to_bool(attr[:dynamic_memory_enabled])
      reply = build_client.new_vm_compound(
        name: attr[:name],
        path: config_root,
        generation: attr[:generation],
        computer_name: computer || hypervisor.name,
        boot_device: attr[:boot_device].presence || 'NetworkAdapter',
        notes: attr[:notes],
        processor_count: attr[:processor_count].to_i,
        memory_startup: attr[:memory_startup].to_i,
        memory_minimum: dynamic_memory ? compound_memory_bound(attr[:memory_minimum]) : nil,
        memory_maximum: dynamic_memory ? compound_memory_bound(attr[:memory_maximum]) : nil,
        dynamic_memory_enabled: dynamic_memory,
        firmware_secure_boot:
          attr[:secure_boot_enabled].nil? ? nil : Foreman::Cast.to_bool(attr[:secure_boot_enabled]),
        secure_boot_template: attr[:secure_boot_template],
        tpm_enabled: attr[:tpm_enabled].nil? ? nil : Foreman::Cast.to_bool(attr[:tpm_enabled]),
        network_adapters: compound_adapter_rows(interfaces, macs, build_client),
        hard_drives: created_disk_rows,
        cluster_role: false,
        start: start && !start_later,
        **compound_optional_attrs(attr)
      )
      # The teardown names PATHS: the rows compose them, the script's guards
      # decide which of the files ever existed.
      place = { build_client: build_client, attr: attr, computer: computer, config_root: config_root }
      paths = created_disk_rows.pluck(:path)
      if reply[:error] == 'FOG_ERROR'
        rollback_compound_failure(reply, vhd_paths: paths, **place)
        raise Fog::Hyperv::Errors::ServiceError,
              "the compound create stopped at the #{reply[:step]} step: #{reply[:message]}"
      end

      machine = compound_machine_model(reply, **place)
      assign_late_macs(machine) if macs.any?(&:nil?)
      machine.start if start_later
      machine
    rescue StandardError
      # The caller does not know this machine yet, so its rollback cannot remove it.
      rollback_compound_failure({ vm_id: machine.id }, vhd_paths: paths, **place) if machine
      raise
    end

    def assign_late_macs(machine)
      adapters = machine.network_adapters.all
      assign_static_macs(machine, adapters) if adapters.any?(&:dynamic_mac_address_enabled)
    end

    def compound_optional_attrs(attr)
      rows = %i[automatic_start_action automatic_stop_action].each_with_object({}) do |key, acc|
        acc[key] = attr[key] if attr[key].present?
      end
      if attr.key?(:expose_virtualization_extensions) && !attr[:expose_virtualization_extensions].nil?
        rows[:expose_virtualization_extensions] = Foreman::Cast.to_bool(attr[:expose_virtualization_extensions])
      end
      rows
    end

    def compound_memory_bound(value)
      int = value.to_i
      int.positive? ? int : nil
    end

    def compound_interface_rows(attr)
      interfaces = nested_attributes_for :interfaces, attr[:interfaces_attributes]
      interfaces.reject! { |iface| iface[:_destroy] == '1' || iface[:_delete] == '1' }
      interfaces
    end

    def compound_adapter_rows(interfaces, macs, build_client)
      return [] if interfaces.empty?

      switch_host = compound_switch_host(build_client)
      interfaces.each_with_index.map do |iface, index|
        compute = iface[:compute_attributes] || iface
        resolved = resolve_nic_switch(compute, switch_host)
        if compute[:switch_id].present? && resolved[:switch_name].blank?
          raise ForemanHyperv::OperationRefused.new(COMPOUND_SWITCH_REFUSAL,
                                                    switch: sanitize_text(compute[:switch_id]))
        end

        row = {}
        row[:name] = compute[:identifier].to_s if compute[:identifier].present?
        row[:switch_name] = resolved[:switch_name].to_s if resolved[:switch_name].present?
        legacy = explicit_legacy(compute)
        row[:is_legacy] = legacy unless legacy.nil?
        mac = macs[index]
        row[:static_mac_address] = mac if mac
        mode = compute[:vlan_operation_mode].to_s.strip
        if mode.present? && mode != 'Untagged'
          row[:vlan_mode] = mode
          row[:vlan_id] = compute[:access_vlan_id] if compute[:access_vlan_id].present?
          row[:native_vlan_id] = compute[:native_vlan_id] if compute[:native_vlan_id].present?
          if mode == 'Trunk'
            row[:allowed_vlan_ids] = FogExtensions::Hyperv::NetworkAdapter.parse_vlan_list(compute[:allowed_vlan_ids])
          end
        end
        row
      end
    end

    def compound_switch_host(build_client)
      return nil if build_client.equal?(client)

      node_host(build_client)
    end

    # The disk rows. A disk goes to the volume that its row names, otherwise to the folder of the
    # machine.
    def compound_disk_rows(attr, config_root)
      volumes = nested_attributes_for :volumes, attr[:volumes_attributes]
      volumes.reject! { |vol| vol[:_delete] == '1' || vol[:_destroy] == '1' }
      volumes.map do |vol|
        storage = volume_storage(attr, vol)
        folder = storage ? [storage.id, attr[:name]] : [config_root, attr[:name]]
        basename = vol[:basename].presence || 'Disk'
        { path: "#{folder.join('\\')}\\#{basename}.vhdx", size_bytes: vol[:size_bytes].to_i,
          dynamic: volume_disk_type(vol[:disk_type]) == 'Dynamic' }
      end
    end

    # The machine model from the rows of the answer and the identity that the create asked for.
    def compound_machine_model(reply, build_client:, attr:, computer:, config_root:)
      machine = build_client.servers.load([reply[:vm] || {}]).first
      machine.computer_name = computer || hypervisor.name
      machine.path = [config_root, attr[:name]].join('\\')
      machine
    end

    # Removes the machine of a failed create and the disks this call made, by the id in the
    # answer. Without an id there is nothing to remove. A failed rollback only warns, so it
    # never hides the create error.
    # rubocop:disable-next Metrics/ParameterLists
    def rollback_compound_failure(reply, build_client:, attr:, computer:, config_root:, vhd_paths:)
      vm_id = reply[:vm_id].to_s.strip
      return if vm_id.empty?

      machine = build_client.servers.new(
        id: vm_id, name: attr[:name], computer_name: computer || hypervisor.name,
        path: [config_root, attr[:name]].join('\\')
      )
      machine.teardown(delete_vhd_paths: vhd_paths, underlying: false, remove_cluster_role: false)
    rescue StandardError => e
      logger.warn "The compound create's rollback could not finish: #{e.class}"
    end

    # Picks a static MAC for every new adapter: its registered one, or the next free one of the
    # node's range. The caller handles an adapter that got none.
    def preassign_static_macs(interfaces, build_client, machine_name, also_taken: [])
      return [] if interfaces.empty?

      # Every registered MAC is known before the first one is picked: a later row
      # may hold the address that an earlier row would get.
      registered = interfaces.map { |iface| registered_mac(iface) }
      taken = mac_inventory_on(build_client) + assigned_macs_on_this_resource + registered + also_taken
      claims = MacClaims.new(logger)
      registered.compact.each { |mac| claims.take(mac) }
      allocator = MacAllocator.new(host_mac_range(build_client), taken: taken, seed: machine_name, claims: claims)
      registered.map { |mac| mac || allocator.next_free }
    end

    # The row's registered MAC as bare hex, or nil.
    def registered_mac(iface)
      compute = iface[:compute_attributes] || {}
      raw = compute[:mac_address].presence || compute[:mac].presence ||
            iface[:mac].presence || iface[:registered_mac].presence
      FogExtensions::Hyperv::NetworkAdapter.bare_mac(raw)
    end
  end
end
