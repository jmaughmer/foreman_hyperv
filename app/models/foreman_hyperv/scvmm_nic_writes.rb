# frozen_string_literal: true

module ForemanHyperv
  # SCVMM adapter edits and the job wait's NIC reconciliation; the input gates live in ScvmmInterfaces.
  module ScvmmNicWrites
    extend ActiveSupport::Concern

    # Set-SCVirtualNetworkAdapter carries no logical-switch parameter, so a binding change refuses.
    SCVMM_LOGICAL_SWITCH_EDIT_REFUSAL =
      N_('An SCVMM network adapter\'s logical switch binding cannot be changed on an existing ' \
         'adapter: the SCVMM Set-SCVirtualNetworkAdapter verb carries no logical-switch ' \
         'parameter. The requested change was refused, not dropped, and the adapter keeps its ' \
         'current binding — recreate the adapter with the switch named, or change the binding ' \
         'in the VMM console.')

    # No add parameter set binds a machine together with a logical switch.
    SCVMM_LOGICAL_SWITCH_ADD_REFUSAL =
      N_('An SCVMM network adapter cannot be added with a logical switch binding: no SCVMM ' \
         'New-SCVirtualNetworkAdapter parameter set carries a machine together with a logical ' \
         'switch, so the add cannot carry one. The requested change was refused, not ' \
         'dropped — the logical switch is a create-time fact on this fabric: name the switch on ' \
         'the machine\'s create, or bind it in the VMM console after the add.')

    # A live adapter is never rebound under power; a dynamic MAC defers until the machine is off.
    SCVMM_MAC_RUNNING_REFUSAL =
      N_('Stop the virtual machine before changing a static MAC address')

    # The verb carries no unbind, so a blanked network refuses rather than being ignored.
    SCVMM_NETWORK_CLEAR_REFUSAL =
      N_('An SCVMM network adapter\'s VM network binding cannot be cleared on an existing adapter: ' \
         'the SCVMM Set-SCVirtualNetworkAdapter verb carries no unbind parameter, so a blanked ' \
         'network field would be silently ignored. The clear was refused, not dropped — remove ' \
         'the adapter and add one without the network, or change the binding in the VMM console.')

    SCVMM_MAC_REQUIRED_REFUSAL =
      N_('A network adapter added to an SCVMM machine needs a MAC address or a MAC address pool: without ' \
         'one the adapter would get a dynamic address that Foreman does not know. Nothing was changed.')

    # A binding sent blank on an otherwise binding-less row is a resubmission, not a clear.
    SCVMM_BINDING_KEYS = %i[vm_network_id vm_subnet_id logical_switch_id port_classification_id].freeze

    IP_FAMILIES = [
      { pool: :ipv4_address_pool_id, addresses: :ipv4_addresses, address: :ip,
        grant: :ipv4_address_pool, grant_address: :ip_address },
      { pool: :ipv6_address_pool_id, addresses: :ipv6_addresses, address: :ip6,
        grant: :ipv6_address_pool, grant_address: :ip6_address }
    ].freeze

    protected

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
        kept = (nic.compute_attributes || {}).except('mac_address')
        nic.compute_attributes = kept.merge('identity' => adapter[:id].to_s)
        mac = FogExtensions::Hyperv::NetworkAdapter.normalize_mac(adapter[:mac_address].to_s.delete(':-'))
        nic.mac = mac if mac.present?
        nic.save!
      end
      return nil if adapters.size == nics.size

      logger.warn "Hyperv #{name}: #{adapters.size} adapter(s) != #{nics.size} interface(s); extras unmapped"
    end

    private

    # Rows Foreman stores with no adapter answer for, and already-removed adapters, are left alone.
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

    # A second save must not take a second address from the pool that already granted one.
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

    def scvmm_mac_already_held?(row, explicit)
      scvmm_same_mac?(row, explicit) && !row[:mac_address_type].to_s.casecmp?('dynamic')
    end

    def scvmm_same_mac?(row, explicit)
      row && scvmm_mac_compare(row[:mac_address]) == scvmm_mac_compare(explicit)
    end

    def scvmm_pool_grant_held?(row, pool)
      row && row[:mac_address_pool_id].to_s.casecmp(pool.to_s).zero? && row[:mac_address].present?
    end

    def scvmm_mac_compare(value)
      value.to_s.delete(':-').downcase
    end

    # Answers whether to hold the MAC back: a dynamic adapter defers and logs, a changed static MAC refuses.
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

    def scvmm_refuse_logical_switch_edit!(compute, row)
      ref = compute[:logical_switch_id]
      return if ref.nil?

      wanted = ref.to_s.strip.downcase
      return if wanted.empty? && !scvmm_binding_ask?(compute, except: :logical_switch_id)

      current = row.nil? ? nil : row[:logical_switch_id].to_s.strip.downcase
      return if wanted == current

      raise ForemanHyperv::OperationRefused, format(_(SCVMM_LOGICAL_SWITCH_EDIT_REFUSAL))
    end

    def scvmm_binding_ask?(compute, except:)
      (SCVMM_BINDING_KEYS - [except]).any? { |key| compute[key].presence }
    end

    def scvmm_refuse_logical_switch_add!(compute)
      return if compute[:logical_switch_id].blank?

      raise ForemanHyperv::OperationRefused, format(_(SCVMM_LOGICAL_SWITCH_ADD_REFUSAL))
    end

    # A blank VLAN means no change; a VLAN id turns VLANs on; unchanged fields are omitted.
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

    def scvmm_changed_pool_addresses(compute, row)
      return [] unless row

      IP_FAMILIES.select { |family| scvmm_family_pool_changed?(row, compute, family[:pool]) }
                 .flat_map { |family| Array(row[family[:addresses]]) }
    end

    def scvmm_family_pool_changed?(row, compute, pool_key)
      return false unless compute.key?(pool_key)
      return false if row[pool_key].blank?
      return false if compute[pool_key].blank? && SCVMM_BINDING_KEYS.none? { |key| compute[key].presence }

      compute[pool_key].blank? || !row[pool_key].to_s.casecmp(compute[pool_key].to_s).zero?
    end
  end
end
