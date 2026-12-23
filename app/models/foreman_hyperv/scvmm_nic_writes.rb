# frozen_string_literal: true

module ForemanHyperv
  # The SCVMM adapter rows of a machine edit, and the job wait's NIC
  # reconciliation. Each row passes every gate here; ScvmmDeviceEdits sends all
  # of them in one call. The gates live in ScvmmInterfaces.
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

    # A new adapter on an existing machine cannot get a logical switch: no parameter set of the
    # cmdlet takes both. Only the create can, so this is refused.
    SCVMM_LOGICAL_SWITCH_ADD_REFUSAL =
      N_('An SCVMM network adapter cannot be added with a logical switch binding: no SCVMM ' \
         'New-SCVirtualNetworkAdapter parameter set carries a machine together with a logical ' \
         'switch, so the add cannot carry one. The requested change was refused, not ' \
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

    # Every adapter is static, with a MAC address that Foreman or a pool supplies.
    SCVMM_MAC_REQUIRED_REFUSAL =
      N_('A network adapter added to an SCVMM machine needs a MAC address or a MAC address pool: without ' \
         'one the adapter would get a dynamic address that Foreman does not know. Nothing was changed.')

    # The fabric bindings an adapter row can name. A binding sent blank on a
    # row naming no other binding is a resubmission, not a clear: the host
    # edit form renders every binding blank for an adapter Foreman stored by
    # identity alone, and such a row must not veto an unrelated edit.
    SCVMM_BINDING_KEYS = %i[vm_network_id vm_subnet_id logical_switch_id port_classification_id].freeze

    # Per address family: the pool and addresses of the adapter's row, Foreman's
    # own address, and fog's two grant keys.
    IP_FAMILIES = [
      { pool: :ipv4_address_pool_id, addresses: :ipv4_addresses, address: :ip,
        grant: :ipv4_address_pool, grant_address: :ip_address },
      { pool: :ipv6_address_pool_id, addresses: :ipv6_addresses, address: :ip6,
        grant: :ipv6_address_pool, grant_address: :ip6_address }
    ].freeze

    protected

    # The job wait's NIC reconciliation: the finisher's VERIFIED adapter rows
    # land on the host's physical interfaces — no second read pays the wire.
    def scvmm_reconcile_host_nics(host, result)
      return nil unless host

      adapters = Array(result[:network_adapters])
      return nil if adapters.empty?

      nics = host.interfaces.select(&:physical?)
      if nics.empty?
        logger.warn "Hyperv #{name}: the machine carries #{adapters.size} adapter(s) but the host has none"
        return nil
      end

      adapters.first(nics.size).each_with_index do |adapter, index|
        nic = nics[index]
        # The MAC lands below; a leftover request would hide a later change of it.
        kept = (nic.compute_attributes || {}).except('mac_address')
        nic.compute_attributes = kept.merge('identity' => adapter[:id].to_s)
        # A powered-off dynamic-MAC adapter reports nil, "", or all-zero: the
        # guard preserves the NIC's MAC, and only the identity rides the row.
        mac = FogExtensions::Hyperv::NetworkAdapter.normalize_mac(adapter[:mac_address].to_s.delete(':-'))
        nic.mac = mac if mac.present?
        nic.save!
      end
      return nil if adapters.size == nics.size

      logger.warn "Hyperv #{name}: #{adapters.size} adapter(s) != #{nics.size} interface(s); extras unmapped"
    end

    private

    # One row per adapter that changes. Left alone: a row that Foreman stores but
    # no adapter answers for (an id without an identity), and the removal of an
    # adapter that is already gone, so a failed save can be repeated.
    def scvmm_adapter_edits(vm, interfaces, adapters)
      adapters_by_id = adapters.index_by { |adapter| adapter[:id].to_s.downcase }
      interfaces.filter_map do |interface|
        compute = scvmm_nic_compute(interface)
        identity = compute[:identity].presence
        row = adapters_by_id[identity.to_s.downcase]
        if scvmm_marked_for_removal?(interface)
          scvmm_adapter_removal(identity, row) if row
        elsif identity
          scvmm_adapter_change(vm, compute, row)
        elsif interface[:id].blank?
          scvmm_adapter_addition(compute)
        end
      end
    end

    # A removed adapter gives back every address it holds from a pool.
    def scvmm_adapter_removal(identity, row)
      held = IP_FAMILIES.select { |family| row[family[:pool]] }
      { action: 'remove', network_adapter_id: identity,
        revoke_ip_addresses: held.flat_map { |family| Array(row[family[:addresses]]) } }
    end

    def scvmm_adapter_change(vm, compute, row)
      compute = scvmm_without_answered_pool(compute, row)
      scvmm_gate_nic(compute)
      scvmm_refuse_logical_switch_edit!(compute, row)
      scvmm_refuse_network_clear!(compute, row)
      mac_deferred = scvmm_gate_running_mac!(vm, compute, row)
      edits = scvmm_nic_edits(compute, row)
      scvmm_apply_vlan_clear!(edits, compute, row)
      edits.merge!(scvmm_mac_edit(compute, row)) unless mac_deferred
      edits.merge!(scvmm_ip_edit(compute, row))
      released = scvmm_changed_pool_addresses(compute, row)
      return if edits.empty? && released.empty?

      { action: 'set', network_adapter_id: compute[:identity], revoke_ip_addresses: released, **edits }
    end

    def scvmm_adapter_addition(compute)
      scvmm_gate_nic(compute)
      scvmm_refuse_logical_switch_add!(compute)
      mac = scvmm_mac_edit(compute, nil)
      raise ForemanHyperv::OperationRefused, _(SCVMM_MAC_REQUIRED_REFUSAL) if mac.empty?

      { action: 'add', **scvmm_nic_edits(compute), **mac, **scvmm_ip_edit(compute, nil) }
    end

    # A second save must not take a second address. The form keeps sending the pool
    # that gave the first one, and that pool must not hide a MAC changed in Foreman.
    def scvmm_without_answered_pool(compute, row)
      pool = compute[:mac_address_pool_id].presence
      pool && scvmm_pool_grant_held?(row, pool) ? compute.merge(mac_address_pool_id: nil) : compute
    end

    def scvmm_mac_edit(compute, row)
      ask = scvmm_nic_mac_ask(compute) || scvmm_stored_mac(compute, row)
      return scvmm_mac_already_held?(row, ask) ? {} : { mac_address: ask } if ask

      pool = compute[:mac_address_pool_id].presence
      pool ? { mac_address_pool: pool } : {}
    end

    # The web form sends no MAC for a saved interface, so Foreman's stored one counts,
    # unless the row asks for a new address from a pool.
    def scvmm_stored_mac(compute, row)
      compute[:stored_mac].presence if row && compute[:mac_address_pool_id].blank?
    end

    def scvmm_ip_edit(compute, row)
      IP_FAMILIES.each_with_object({}) do |family, edits|
        pool = compute[family[:pool]].presence
        next unless pool
        next if row && row[family[:pool]].to_s.casecmp(pool.to_s).zero? && row[family[:addresses]].present?

        edits[family[:grant]] = pool
        address = compute[family[:address]].presence
        edits[family[:grant_address]] = address if address
      end
    end

    # A Dynamic adapter can lose its address, so the right address alone is not enough.
    def scvmm_mac_already_held?(row, explicit)
      scvmm_same_mac?(row, explicit) && !row[:mac_address_type].to_s.casecmp?('dynamic')
    end

    def scvmm_same_mac?(row, explicit)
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

    # Refuses a new static MAC on a running machine. An adapter with a dynamic MAC keeps it
    # until the machine is off, which is logged. Answers whether to hold the MAC back.
    def scvmm_gate_running_mac!(vm, compute, row)
      state = vm.state if vm.respond_to?(:state)
      return false unless state == :Running

      asked = scvmm_nic_mac_ask(compute)
      ask = asked || scvmm_stored_mac(compute, row)
      return false unless ask
      return false if scvmm_mac_already_held?(row, ask)

      other_mac = asked && row && row[:mac_address].present? && !scvmm_same_mac?(row, asked)
      raise ForemanHyperv::OperationRefused, format(_(SCVMM_MAC_RUNNING_REFUSAL)) if other_mac

      logger.warn "Hyperv #{name}: the machine is running; the static MAC address that Foreman has " \
                  "for adapter #{compute[:identity]} waits for a save while the machine is off"
      true
    end

    # The logical switch of an adapter cannot change. The same switch, or none named, is fine;
    # anything else is refused, also when the current one is unknown. A blank switch on a row
    # naming no other binding asks nothing — the resubmitted host-edit row, not an unbind.
    def scvmm_refuse_logical_switch_edit!(compute, row)
      ref = compute[:logical_switch_id]
      return if ref.nil?

      wanted = ref.to_s.strip.downcase
      return if wanted.empty? && !scvmm_binding_ask?(compute, except: :logical_switch_id)

      current = row.nil? ? nil : row[:logical_switch_id].to_s.strip.downcase
      return if wanted == current

      raise ForemanHyperv::OperationRefused, format(_(SCVMM_LOGICAL_SWITCH_EDIT_REFUSAL))
    end

    # Whether the row names a binding other than the one under judgement: the
    # signal that a blank there is a deliberate clear, not a resubmission.
    def scvmm_binding_ask?(compute, except:)
      (SCVMM_BINDING_KEYS - [except]).any? { |key| compute[key].presence }
    end

    # The add seam's LS refusal (the mirror of the edit seam's above): the
    # add verb cannot carry a switch at all (measured: no parameter set binds
    # a machine with one), so an add naming a switch refuses before any wire.
    # A blank ask names no switch — it rides, carrying nothing.
    def scvmm_refuse_logical_switch_add!(compute)
      return if compute[:logical_switch_id].blank?

      raise ForemanHyperv::OperationRefused, format(_(SCVMM_LOGICAL_SWITCH_ADD_REFUSAL))
    end

    # The changes in the names of the fog request. A blank VLAN means no change, and a VLAN id
    # turns VLANs on. Unchanged fields on an existing adapter are omitted so no-op saves skip SCVMM.
    def scvmm_nic_edits(compute, row = nil)
      vlan_id = scvmm_blank_to_nil(compute[:vlan_id])
      vlans_enabled = scvmm_blank_to_nil(compute[:vlan_enabled])
      vlans_enabled = true if vlans_enabled.nil? && vlan_id.present?
      vlan_unchanged = row && scvmm_vlan_unchanged?(row, vlans_enabled, vlan_id)

      {
        vm_network: scvmm_changed_ref(row, :vm_network_id, compute[:vm_network_id]),
        vm_subnet: scvmm_changed_ref(row, :vm_subnet_id, compute[:vm_subnet_id]),
        port_classification: scvmm_changed_ref(row, :port_classification_id, compute[:port_classification_id]),
        vlans_enabled: vlan_unchanged ? nil : vlans_enabled,
        vlan_id: vlan_unchanged ? nil : vlan_id
      }.compact
    end

    def scvmm_changed_ref(row, key, value)
      wanted = value.presence
      return nil unless wanted
      return wanted unless row

      row[key].to_s.casecmp?(wanted.to_s) ? nil : wanted
    end

    def scvmm_vlan_unchanged?(row, vlans_enabled, vlan_id)
      return false if vlans_enabled.nil? && vlan_id.nil?

      same_flag = vlans_enabled.nil? || row[:vlan_enabled] == Foreman::Cast.to_bool(vlans_enabled)
      same_id = vlan_id.nil? || row[:vlan_id].to_i == vlan_id.to_i
      same_flag && same_id
    end

    # A named-blank VLAN on an adapter that carries one is a clear ask —
    # it rides vlans_enabled false instead of being stripped by .compact.
    # A blank on a row naming no binding is a resubmission, not a clear.
    def scvmm_apply_vlan_clear!(edits, compute, row)
      return unless compute.key?(:vlan_id) && compute[:vlan_id].blank?
      return unless row && row[:vlan_enabled]
      return unless SCVMM_BINDING_KEYS.any? { |key| compute[key].presence }

      edits[:vlans_enabled] = false
    end

    def scvmm_refuse_network_clear!(compute, row)
      return unless compute.key?(:vm_network_id) && compute[:vm_network_id].blank?
      return unless row && row[:vm_network_id].present?
      return unless scvmm_binding_ask?(compute, except: :vm_network_id)

      raise ForemanHyperv::OperationRefused, format(_(SCVMM_NETWORK_CLEAR_REFUSAL))
    end

    def scvmm_blank_to_nil(value)
      value.is_a?(String) && value.strip.empty? ? nil : value
    end

    # The addresses of each family whose pool the edit changes or clears. An edit
    # that never names the pool key changes nothing.
    def scvmm_changed_pool_addresses(compute, row)
      return [] unless row

      IP_FAMILIES.select { |family| scvmm_family_pool_changed?(row, compute, family[:pool]) }
                 .flat_map { |family| Array(row[family[:addresses]]) }
    end

    def scvmm_family_pool_changed?(row, compute, pool_key)
      return false unless compute.key?(pool_key)
      return false if row[pool_key].blank?
      # A blank pool on a row naming no binding is a resubmission, not a
      # release: the host form renders the pool blank unless its type opens it.
      return false if compute[pool_key].blank? && !SCVMM_BINDING_KEYS.any? { |key| compute[key].presence }

      compute[pool_key].blank? || !row[pool_key].to_s.casecmp(compute[pool_key].to_s).zero?
    end
  end
end
