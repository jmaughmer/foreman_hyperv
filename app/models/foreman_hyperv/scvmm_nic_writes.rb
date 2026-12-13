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

    # The running machine's static-MAC guard: a live adapter is never rebound
    # under power — the ask refuses. A DYNAMIC adapter on a running machine
    # does not refuse: the write defers until the machine is off, and the
    # deferral is logged, never silent.
    SCVMM_MAC_RUNNING_REFUSAL =
      N_('Stop the virtual machine before changing a static MAC address')

    # The wire carries no unbind — a blanked VM network on an edit would be
    # silently ignored, so it refuses naming the adapter instead.
    SCVMM_NETWORK_CLEAR_REFUSAL =
      N_('An SCVMM network adapter\'s VM network binding cannot be cleared on an existing adapter: ' \
         'the SCVMM Set-SCVirtualNetworkAdapter verb carries no unbind parameter, so a blanked ' \
         'network field would be silently ignored. The clear was refused, not dropped — remove ' \
         'the adapter and add one without the network, or change the binding in the VMM console.')

    # The grant families the adapter row answers: the pool the row holds, the
    # addresses it holds, and the ask's Foreman address (D7). One table serves
    # the revoke and the grant legs, so the two can never disagree.
    IP_FAMILIES = [
      { pool: :ipv4_address_pool_id, addresses: :ipv4_addresses, address: :ip },
      { pool: :ipv6_address_pool_id, addresses: :ipv6_addresses, address: :ip6 }
    ].freeze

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

    # The grants, in the probe's order: the static MAC (the ask — an explicit
    # address or Foreman's registered one — then the pool grant) then the IP
    # pools (Foreman-IP-first). The row is the adapter's CURRENT state on an
    # edit: a grant the row already answers is held, never re-granted (a
    # retry must never double-allocate the pool), and a deferred MAC ask (the
    # running machine's guard) holds the set leg alone.
    def scvmm_apply_nic_grants(vm, adapter, compute, row: nil, mac_deferred: false)
      adapter_id = adapter[:id]
      ask = mac_deferred ? nil : scvmm_nic_mac_ask(compute)
      if ask
        scvmm_set_static_mac(vm, adapter_id, ask) unless scvmm_mac_already_held?(row, ask)
      elsif (pool = compute[:mac_address_pool_id].presence)
        unless scvmm_pool_grant_held?(row, pool)
          client.grant_scvmm_mac_address(id: scvmm_wire_id(vm), network_adapter_id: adapter_id,
                                         mac_address_pool: pool)
        end
      end
      scvmm_grant_ip_pools(vm, adapter_id, compute, row)
    end

    def scvmm_set_static_mac(vm, adapter_id, explicit)
      client.set_scvmm_vm_network_adapter(id: scvmm_wire_id(vm), network_adapter_id: adapter_id,
                                          mac_address: explicit, mac_address_type: 'Static')
    end

    def scvmm_mac_already_held?(row, explicit)
      row && scvmm_mac_compare(row[:mac_address]) == scvmm_mac_compare(explicit)
    end

    def scvmm_pool_grant_held?(row, pool)
      row && row[:mac_address_pool_id].to_s.casecmp(pool.to_s).zero? && row[:mac_address].present?
    end

    # The bare 12-hex comparison vocabulary (the same normalization the MAC
    # match rides): separators and casing are not differences.
    def scvmm_mac_compare(value)
      value.to_s.delete(':-').downcase
    end

    # Grant only what changed — an adapter already holding an
    # address of the family on the SAME pool keeps it.
    def scvmm_grant_ip_pools(vm, adapter_id, compute, row = nil)
      IP_FAMILIES.each do |family|
        pool = compute[family[:pool]].presence
        next unless pool
        next if row && row[family[:pool]].to_s.casecmp(pool.to_s).zero? && row[family[:addresses]].present?

        client.grant_scvmm_ip_address(id: scvmm_wire_id(vm), network_adapter_id: adapter_id,
                                      ip_address_pool: pool, ip_address: compute[family[:address]].presence)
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
      scvmm_refuse_network_clear!(compute, row)
      mac_deferred = scvmm_gate_running_mac!(vm, compute, row)
      edits = scvmm_nic_edits(compute)
      scvmm_apply_vlan_clear!(edits, compute, row)
      scvmm_revoke_changed_families(vm, identity, row, compute)
      scvmm_write_nic_edits(vm, identity, edits)
      return unless scvmm_nic_needs_grant?(compute)

      scvmm_apply_nic_grants(vm, { id: identity }, compute, row: row, mac_deferred: mac_deferred)
    end

    # The running machine's MAC guard: a named MAC that differs from the
    # adapter's current static MAC refuses — a live adapter is never rebound
    # under power. A running DYNAMIC adapter with a named MAC defers instead:
    # the write waits for the machine to be off, logged, never silent. Answers
    # whether the MAC ask must be held from the wire.
    def scvmm_gate_running_mac!(vm, compute, row)
      state = vm.state if vm.respond_to?(:state)
      return false unless state == :Running

      ask = scvmm_nic_mac_ask(compute)
      return false unless ask
      return false if scvmm_mac_already_held?(row, ask)
      raise ForemanHyperv::OperationRefused, format(_(SCVMM_MAC_RUNNING_REFUSAL)) if row && row[:mac_address].present?

      logger.warn "Hyperv #{name}: the machine is running and the adapter is dynamic; " \
                  "the static MAC ask for adapter #{compute[:identity]} defers until the machine is off"
      true
    end

    # The set verb rides only an edit that carries one — a
    # grant-only edit never composes an empty Set-.
    def scvmm_write_nic_edits(vm, identity, edits)
      return unless edits.any?

      client.set_scvmm_vm_network_adapter(id: scvmm_wire_id(vm), network_adapter_id: identity, **edits)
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
    # form field never reaches the wire as a value. A VLAN id without
    # the flag rides the flag — an adapter the edit gives a VLAN means it, and
    # Set- carries both as one decision.
    def scvmm_nic_edits(compute)
      vlan_id = scvmm_blank_to_nil(compute[:vlan_id])
      vlans_enabled = scvmm_blank_to_nil(compute[:vlan_enabled])
      vlans_enabled = true if vlans_enabled.nil? && vlan_id.present?

      {
        vm_network: compute[:vm_network_id].presence,
        vm_subnet: compute[:vm_subnet_id].presence,
        port_classification: compute[:port_classification_id].presence,
        vlans_enabled: vlans_enabled,
        vlan_id: vlan_id
      }.compact
    end

    # A named-blank VLAN on an adapter that carries one is a clear ask —
    # it rides vlans_enabled false instead of being stripped by .compact.
    def scvmm_apply_vlan_clear!(edits, compute, row)
      return unless compute.key?(:vlan_id) && compute[:vlan_id].blank?
      return unless row && row[:vlan_enabled]

      edits[:vlans_enabled] = false
    end

    def scvmm_refuse_network_clear!(compute, row)
      return unless compute.key?(:vm_network_id) && compute[:vm_network_id].blank?
      return unless row && row[:vm_network_id].present?

      raise ForemanHyperv::OperationRefused, format(_(SCVMM_NETWORK_CLEAR_REFUSAL))
    end

    def scvmm_blank_to_nil(value)
      value.is_a?(String) && value.strip.empty? ? nil : value
    end

    # Revoke ONLY the family whose pool the edit changed — a pool
    # cleared or repooled returns the addresses it granted; an untouched family
    # keeps its allocation. The family changed when the edit names the pool key
    # and the named pool differs from the one the adapter holds (blank names no
    # pool: clearing the field is the clear ask). An edit that never names the
    # key carries no pool intent and changes nothing.
    def scvmm_revoke_changed_families(vm, identity, row, compute)
      return unless row

      IP_FAMILIES.each do |family|
        next unless scvmm_family_pool_changed?(row, compute, family[:pool])

        Array(row[family[:addresses]]).each do |address|
          client.revoke_scvmm_ip_address(id: scvmm_wire_id(vm), network_adapter_id: identity,
                                         ip_address: address)
        end
      end
    end

    def scvmm_family_pool_changed?(row, compute, pool_key)
      return false unless compute.key?(pool_key)
      return false if row[pool_key].blank?

      compute[pool_key].blank? || !row[pool_key].to_s.casecmp(compute[pool_key].to_s).zero?
    end

    # The removal path revokes EVERY family the adapter holds — the adapter
    # leaves the machine, and no allocation may outlive it.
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
