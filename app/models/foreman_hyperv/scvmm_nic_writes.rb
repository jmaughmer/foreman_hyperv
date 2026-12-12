# frozen_string_literal: true

module ForemanHyperv
  # The SCVMM NIC writes: the probe's post-create grant coupling and the
  # save-path adapter CRUD with its grant revocations. A pool or an explicit
  # static MAC targets an ALREADY-CREATED adapter (Grant-SCMACAddress assigns
  # to an existing adapter, never a create parameter), so the grants ride
  # after the add — and a removal or a re-pool revokes the granted addresses
  # first, the one place the plugin releases pool allocations explicitly.
  # The gates live in ScvmmInterfaces; every write here re-gates first.
  module ScvmmNicWrites
    extend ActiveSupport::Concern

    # The edit seam's LS immutability refusal: Set-SCVirtualNetworkAdapter
    # carries no logical-switch parameter (measured: 55 parameters), so a
    # bind, rebind, or unbind cannot ride the verb — it refuses, never drops.
    SCVMM_LOGICAL_SWITCH_EDIT_REFUSAL =
      N_('An SCVMM network adapter\'s logical switch binding cannot be changed on an existing ' \
         'adapter: the SCVMM Set-SCVirtualNetworkAdapter verb carries no logical-switch ' \
         'parameter. The requested change was refused, not dropped, and the adapter keeps its ' \
         'current binding — recreate the adapter with the switch named, or change the binding ' \
         'in the VMM console.')

    # The add seam's mirror of the edit seam's refusal: no parameter set binds
    # a machine with a logical switch (measured), so a post-create add can
    # never carry one — the ask refuses, never drops. The logical switch is a
    # create-time fact on this fabric: the create rides the JobGroup spine,
    # which carries the switch; the add verb rides the VM set, which cannot.
    SCVMM_LOGICAL_SWITCH_ADD_REFUSAL =
      N_('An SCVMM network adapter cannot be added with a logical switch binding: no SCVMM ' \
         'New-SCVirtualNetworkAdapter parameter set carries a machine together with a logical ' \
         'switch (measured), so the add cannot carry one. The requested change was refused, not ' \
         'dropped — the logical switch is a create-time fact on this fabric: name the switch on ' \
         'the machine\'s create, or bind it in the VMM console after the add.')

    protected

    # The probe's post-create coupling: one compound read answers the adapter
    # identities; the rows pair by index only while the counts match — a
    # wrong grant targets a stranger's adapter, so a mismatch refuses.
    def scvmm_materialize_created_nics(vm, interfaces)
      compute_rows = interfaces.map { |iface| scvmm_nic_compute(iface) }
      return if compute_rows.none? { |compute| scvmm_nic_needs_grant?(compute) }

      adapters = Array(client.get_scvmm_vm_display_summary(id: scvmm_wire_id(vm))[:network_adapters])
      if adapters.size != compute_rows.size
        raise ForemanHyperv::OperationRefused, format(_(ScvmmInterfaces::REFUSAL[:nic_pairing]))
      end

      compute_rows.each_with_index do |compute, index|
        next unless scvmm_nic_needs_grant?(compute)

        scvmm_apply_nic_grants(vm, adapters[index], compute)
      end
    end

    # The job wait's NIC reconciliation: materialized adapters land on the
    # host's physical interfaces (identity + MAC). A NIC-less template answers
    # cleanly; a count mismatch maps what pairs and logs the rest, never refuses.
    def scvmm_reconcile_host_nics(host, server)
      return nil unless host

      adapters = Array(client.get_scvmm_vm_display_summary(id: scvmm_wire_id(server))[:network_adapters])
      return nil if adapters.empty?

      nics = host.interfaces.select(&:physical?)
      if nics.empty?
        logger.warn "Hyperv #{name}: the machine carries #{adapters.size} adapter(s) but the host has none"
        return nil
      end

      adapters.first(nics.size).each_with_index do |adapter, index|
        nic = nics[index]
        nic.compute_attributes = (nic.compute_attributes || {}).merge('identity' => adapter[:id].to_s)
        # A powered-off dynamic-MAC adapter reports nil, "", or all-zero: the
        # guard preserves the NIC's MAC, and only the identity rides the row.
        mac = FogExtensions::Hyperv::NetworkAdapter.normalize_mac(adapter[:mac_address].to_s.delete(':-'))
        nic.mac = mac if mac.present?
        nic.save!
      end
      return nil if adapters.size == nics.size

      logger.warn "Hyperv #{name}: #{adapters.size} adapter(s) != #{nics.size} interface(s); extras unmapped"
    end

    # The save-path NIC edit: removals revoke their granted IP first, updates
    # re-gate and re-pool, new rows add-then-grant. One adapter read serves
    # every row that names an existing identity.
    def scvmm_update_interfaces(vm, attr)
      interfaces = nested_attributes_for :interfaces, attr[:interfaces_attributes]
      return if interfaces.empty?

      touched = interfaces.any? { |iface| scvmm_nic_compute(iface)[:identity].present? }
      adapters_by_id = touched ? scvmm_adapters_by_id(vm) : {}
      interfaces.each do |interface|
        compute = scvmm_nic_compute(interface)
        if interface[:_destroy] == '1' || interface[:_delete] == '1'
          scvmm_remove_nic(vm, compute, adapters_by_id) if compute[:identity].present?
          next
        end
        next if compute[:identity].blank? && interface[:id].present?

        if compute[:identity].present?
          scvmm_update_nic(vm, compute, adapters_by_id)
        else
          scvmm_add_nic(vm, compute)
        end
      end
    end

    private

    # The grants, in the probe's order: the static MAC (explicit set, pool
    # grant) then the IP pools (Foreman-IP-first, D7).
    def scvmm_apply_nic_grants(vm, adapter, compute)
      adapter_id = adapter[:id]
      explicit = scvmm_explicit_mac(compute)
      if explicit
        client.set_scvmm_vm_network_adapter(id: scvmm_wire_id(vm), network_adapter_id: adapter_id,
                                            mac_address: explicit, mac_address_type: 'Static')
      elsif (pool = compute[:mac_address_pool_id].presence)
        client.grant_scvmm_mac_address(id: scvmm_wire_id(vm), network_adapter_id: adapter_id,
                                       mac_address_pool: pool)
      end
      scvmm_grant_ip_pools(vm, adapter_id, compute)
    end

    def scvmm_grant_ip_pools(vm, adapter_id, compute)
      { ipv4_address_pool_id: compute[:ip].presence, ipv6_address_pool_id: compute[:ip6].presence }.each do |key, ip|
        pool = compute[key].presence
        next unless pool

        client.grant_scvmm_ip_address(id: scvmm_wire_id(vm), network_adapter_id: adapter_id,
                                      ip_address_pool: pool, ip_address: ip)
      end
    end

    def scvmm_adapters_by_id(vm)
      summary = client.get_scvmm_vm_display_summary(id: scvmm_wire_id(vm))
      Array(summary[:network_adapters]).index_by { |adapter| adapter[:id].to_s.downcase }
    end

    # Removal revokes the granted addresses first, then takes the adapter.
    def scvmm_remove_nic(vm, compute, adapters_by_id)
      identity = compute[:identity]
      row = adapters_by_id[identity.to_s.downcase]
      scvmm_revoke_ip_grants(vm, identity, row) if row
      client.remove_scvmm_vm_network_adapter(id: scvmm_wire_id(vm), network_adapter_id: identity)
    end

    def scvmm_update_nic(vm, compute, adapters_by_id)
      identity = compute[:identity]
      scvmm_gate_nic(compute)
      row = adapters_by_id[identity.to_s.downcase]
      scvmm_refuse_logical_switch_edit!(compute, row)
      scvmm_revoke_ip_grants(vm, identity, row) if row && scvmm_repooled?(row, compute)
      client.set_scvmm_vm_network_adapter(id: scvmm_wire_id(vm), network_adapter_id: identity,
                                          **scvmm_nic_edits(compute))
      scvmm_apply_nic_grants(vm, { id: identity }, compute) if scvmm_nic_needs_grant?(compute)
    end

    def scvmm_add_nic(vm, compute)
      scvmm_gate_nic(compute)
      scvmm_refuse_logical_switch_add!(compute)
      adapter = client.add_scvmm_vm_network_adapter(id: scvmm_wire_id(vm), **scvmm_nic_edits(compute))
      scvmm_apply_nic_grants(vm, adapter, compute) if scvmm_nic_needs_grant?(compute)
    end

    # The edit seam's LS immutability (the SPLIT's refusal leg): the binding
    # cannot change on an edit, so an edit naming a binding other than the
    # one the adapter already carries — a bind, a rebind, or an unbind —
    # refuses before any wire. An edit naming the binding it already has, or
    # no binding at all, proceeds; Set- never emits an LS parameter. A row
    # the display summary never answered proves nothing: any LS ask against
    # it refuses fail-closed.
    def scvmm_refuse_logical_switch_edit!(compute, row)
      ref = compute[:logical_switch_id]
      return if ref.nil?

      wanted = ref.to_s.strip.downcase
      current = row.nil? ? nil : row[:logical_switch_id].to_s.strip.downcase
      return if wanted == current

      raise ForemanHyperv::OperationRefused, format(_(SCVMM_LOGICAL_SWITCH_EDIT_REFUSAL))
    end

    # The add seam's LS refusal (the mirror of the edit seam's above): the
    # add verb cannot carry a switch at all (measured: no parameter set binds
    # a machine with one), so an add naming a switch refuses before any wire.
    # A blank ask names no switch — it rides, carrying nothing.
    def scvmm_refuse_logical_switch_add!(compute)
      return if compute[:logical_switch_id].blank?

      raise ForemanHyperv::OperationRefused, format(_(SCVMM_LOGICAL_SWITCH_ADD_REFUSAL))
    end

    # The fog NIC verbs' common edit parameters: the wire takes vlans_enabled
    # where the model carries vlan_enabled. Neither NIC verb takes the logical
    # switch (measured: Set- has no such parameter, and no set binds the add
    # verb's machine with one) — both seams refuse an LS ask; the create path
    # is the switch's only ride. An empty-string VLAN key is the gate's own
    # "no VLAN intent" vocabulary — normalized to absence here, so an empty
    # form field never reaches the wire as a value.
    def scvmm_nic_edits(compute)
      {
        vm_network: compute[:vm_network_id].presence,
        vm_subnet: compute[:vm_subnet_id].presence,
        port_classification: compute[:port_classification_id].presence,
        vlans_enabled: scvmm_blank_to_nil(compute[:vlan_enabled]),
        vlan_id: scvmm_blank_to_nil(compute[:vlan_id])
      }.compact
    end

    def scvmm_blank_to_nil(value)
      value.is_a?(String) && value.strip.empty? ? nil : value
    end

    # A re-pool is a new grant question: the old addresses go back before the
    # new pool is asked.
    def scvmm_repooled?(row, compute)
      row[:ipv4_address_pool_id].to_s != compute[:ipv4_address_pool_id].to_s ||
        row[:ipv6_address_pool_id].to_s != compute[:ipv6_address_pool_id].to_s
    end

    def scvmm_revoke_ip_grants(vm, identity, row)
      [{ pool: :ipv4_address_pool_id, addresses: :ipv4_addresses },
       { pool: :ipv6_address_pool_id, addresses: :ipv6_addresses }].each do |grant|
        next unless row[grant[:pool]]

        Array(row[grant[:addresses]]).each do |address|
          client.revoke_scvmm_ip_address(id: scvmm_wire_id(vm), network_adapter_id: identity,
                                         ip_address: address)
        end
      end
    end
  end
end
