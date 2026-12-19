# frozen_string_literal: true

require 'zlib'

module ForemanHyperv
  # The compound direct create: ONE script composes the machine, its settings,
  # the Gen 2 firmware + TPM, the adapters (pre-assigned static MACs, VLANs),
  # the disks and the optional start. The answer drives the rollback without
  # guessing: rows on success, FOG_ERROR naming the failing step and the
  # created machine's id on failure. The cluster role stays a follow-up call —
  # its proof needs the machine's settled storage — so the compound never
  # carries it.
  module VMCompoundCreate
    extend ActiveSupport::Concern

    # A switch the translation listings do not carry, refused before the
    # compound: the compound's vocabulary carries the switch by the NAME every
    # node shares, and a GUID no listing answers has no honest name to ride —
    # a row that quietly dropped it would attach the node's default switch,
    # and the silent miss is the failure this refuses.
    COMPOUND_SWITCH_REFUSAL =
      N_('Refusing to attach the virtual machine to the switch %{switch}: ' \
         'the switch listing that names the machine\'s network answers no ' \
         'switch with that id, and the compound create carries switches by ' \
         'the name the nodes share, never by a GUID. Nothing was asked of ' \
         'the host and nothing was created.')

    protected

    # The one create call: the payload, the wire, and the answer. A FOG_ERROR
    # rolls back by the machine's own id — the fused teardown, one shell — and
    # re-raises as the step's error; success answers the machine model the
    # caller's follow-ups ride. Every parameter is a distinct piece of the
    # resolved create: none can be derived from the others.
    # rubocop:disable-next Metrics/ParameterLists
    def create_machine_compound(attr, build_client:, computer:, config_root:, start:, created_disk_rows:)
      interfaces = compound_interface_rows(attr)
      macs = preassign_static_macs(interfaces, build_client, attr[:name])
      reply = build_client.new_vm_compound(
        name: attr[:name],
        path: config_root,
        generation: attr[:generation],
        computer_name: computer || hypervisor.name,
        boot_device: attr[:boot_device].presence || 'NetworkAdapter',
        notes: attr[:notes],
        processor_count: attr[:processor_count].to_i,
        memory_startup: attr[:memory_startup].to_i,
        memory_minimum: compound_memory_bound(attr[:memory_minimum]),
        memory_maximum: compound_memory_bound(attr[:memory_maximum]),
        dynamic_memory_enabled: Foreman::Cast.to_bool(attr[:dynamic_memory_enabled]),
        firmware_secure_boot:
          attr[:secure_boot_enabled].nil? ? nil : Foreman::Cast.to_bool(attr[:secure_boot_enabled]),
        secure_boot_template: attr[:secure_boot_template],
        tpm_enabled: attr[:tpm_enabled].nil? ? nil : Foreman::Cast.to_bool(attr[:tpm_enabled]),
        network_adapters: compound_adapter_rows(interfaces, macs, build_client),
        hard_drives: created_disk_rows,
        cluster_role: false,
        start: start
      )
      if reply[:error] == 'FOG_ERROR'
        # The teardown names PATHS: the rows compose them, the script's guards
        # decide which of the files ever existed.
        rollback_compound_failure(reply, build_client: build_client, attr: attr,
                                         computer: computer, config_root: config_root,
                                         vhd_paths: created_disk_rows.pluck(:path))
        raise Fog::Hyperv::Errors::ServiceError,
              "the compound create stopped at the #{reply[:step]} step: #{reply[:message]}"
      end

      machine = compound_machine_model(reply, build_client: build_client,
                                              attr: attr, computer: computer, config_root: config_root)
      # The rare fallback: a NIC the pre-assign walk could not place rides
      # dynamic; the post-create walk pins it. Every NIC pre-assigned pays no
      # adapter re-read at all.
      if macs.any?(&:nil?)
        adapters = machine.network_adapters.all
        assign_static_macs(machine, adapters) if adapters.any?(&:dynamic_mac_address_enabled)
      end
      machine
    end

    # A memory bound the create actually carries: a blank or non-positive
    # bound is no bound — the compound carries bounds only with dynamic
    # memory, and a machine that never spoke them speaks no zero.
    def compound_memory_bound(value)
      int = value.to_i
      int.positive? ? int : nil
    end

    # The rows the UI marked for removal before the machine existed never join
    # it.
    def compound_interface_rows(attr)
      interfaces = nested_attributes_for :interfaces, attr[:interfaces_attributes]
      interfaces.reject! { |iface| iface[:_destroy] == '1' || iface[:_delete] == '1' }
      interfaces
    end

    # The adapter rows the compound carries: the resolved switch name, the
    # pre-assigned static MAC, the explicit legacy intent, and the VLAN the
    # row asked for — the contract's own vocabulary, and no more.
    def compound_adapter_rows(interfaces, macs, build_client)
      # No interfaces, no rows — and no switch-host report read for rows that
      # will never exist: the machine-less dial a routed create owes nobody.
      return [] if interfaces.empty?

      switch_host = compound_switch_host(build_client)
      interfaces.each_with_index.map do |iface, index|
        compute = iface[:compute_attributes] || iface
        resolved = resolve_nic_switch(compute, switch_host)
        # The translation lists answer the form's GUID or the row carries no
        # switch to translate: an id no listing answers refuses here — before
        # the compound, before any wire — naming the switch nothing can deliver.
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
          row[:allowed_vlan_ids] = compute[:allowed_vlan_ids] if compute[:allowed_vlan_ids].present?
        end
        row
      end
    end

    # The host answering the machine's switch names, ahead of the machine: a
    # routed create's client IS the target node's; the endpoint's own is the
    # default read.
    def compound_switch_host(build_client)
      return nil if build_client.equal?(client)

      node_host(build_client)
    end

    # The disk rows: each volume's own CSV when the row names one, the
    # machine's folder otherwise — the composition fog's own VHD path made,
    # made here where the compound can carry it.
    def compound_disk_rows(attr, config_root)
      volumes = nested_attributes_for :volumes, attr[:volumes_attributes]
      volumes.reject! { |vol| vol[:_delete] == '1' || vol[:_destroy] == '1' }
      volumes.map do |vol|
        storage = volume_storage(attr, vol)
        folder = storage ? [storage.id, attr[:name]] : [config_root, attr[:name]]
        basename = vol[:basename].presence || 'Disk'
        { path: "#{folder.join('\\')}\\#{basename}.vhdx", size_bytes: vol[:size_bytes].to_i, dynamic: true }
      end
    end

    # The machine model the follow-ups ride: the answer's own rows, plus the
    # identity the create asked for (the answer carries none of it).
    def compound_machine_model(reply, build_client:, attr:, computer:, config_root:)
      machine = build_client.servers.load([reply[:vm] || {}]).first
      machine.computer_name = computer || hypervisor.name
      machine.path = [config_root, attr[:name]].join('\\')
      machine
    end

    # The FOG_ERROR rollback: the machine's id rides the answer, so nothing is
    # guessed. One fused shell brings the machine and this call's own disk
    # files down; the script's guards skip files that were never created, and
    # the folder itself stays, exactly as the scoped rollback always has. A
    # blank id means the machine never came to be: nothing to roll back. A
    # rollback that cannot finish warns — it must never mask the create error.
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

    # The static-MAC walk, ahead of the machine: every NIC's MAC resolved
    # BEFORE the create — the registered MAC rides as-is, the rest step
    # through the target node's administered range once, deduped against the
    # host's own inventory and Foreman's. The compound carries the answers; a
    # NIC is never created dynamic and re-pinned after the fact — except a row
    # the walk could not place, which rides the post-create walk.
    def preassign_static_macs(interfaces, build_client, machine_name)
      macs = Array.new(interfaces.size)
      return macs if interfaces.empty?

      bounds = compound_mac_range(build_client)
      taken = (mac_inventory_on(build_client) | assigned_macs_on_this_resource).to_set
      min, max = bounds || [0, 0]
      span = bounds ? max - min + 1 : 0
      start = bounds ? Zlib.crc32(machine_name.to_s) % span : 0
      cursor = 0

      interfaces.each_with_index do |iface, index|
        asked = registered_mac(iface)
        if asked
          macs[index] = asked
          taken << asked
          next
        end

        while cursor < span
          candidate = format('%012X', min + ((start + cursor) % span))
          cursor += 1
          next if taken.include?(candidate)

          taken << candidate
          macs[index] = candidate
          break
        end
      end
      macs
    end

    # The row's registered MAC in the walk's bare-hex shape, or nil: Foreman's
    # own answer rides as-is; the walk picks the rest.
    def registered_mac(iface)
      compute = iface[:compute_attributes] || iface
      FogExtensions::Hyperv::NetworkAdapter.normalize_mac(compute[:mac])&.delete(':')&.upcase
    end

    # The target node's administered MAC range as integers, or nil when it
    # does not answer: the routed create reads THAT node's own range (the
    # report the config root already resolved), the endpoint's own the default.
    def compound_mac_range(build_client)
      host = if build_client.equal?(client)
               hypervisor
             else
               node_host(build_client) || build_client.hosts.new({})
             end
      min = host.mac_address_minimum.to_s.delete(':').upcase
      max = host.mac_address_maximum.to_s.delete(':').upcase
      return nil unless /\A\h{12}\z/.match?(min) && /\A\h{12}\z/.match?(max)

      bounds = [min.to_i(16), max.to_i(16)]
      bounds if bounds[0] <= bounds[1]
    rescue StandardError => e
      logger.warn "The host MAC range read failed: #{e.class}"
      nil
    end
  end
end
