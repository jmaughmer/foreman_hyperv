# frozen_string_literal: true

module ForemanHyperv
  # The SCVMM NIC gates: the seven fail-closed validations every adapter
  # intent rides BEFORE any wire, checked against the cached fabric. A
  # node-direct mutation drifts the fabric and leaks pool allocations, so
  # SCVMM mode routes every NIC change through these gates — the direct
  # host-range MAC walk never runs in this mode. The grant-coupled writes
  # ride ScvmmNicWrites.
  module ScvmmInterfaces
    extend ActiveSupport::Concern

    # 802.1Q's bounds, the same the direct VLAN writers ride.
    VLAN_RANGE = 1..4094

    REFUSAL = {
      network: N_('The VM network %<value>s is not one of this fabric\'s VM networks; nothing was attached'),
      host_missing: N_('The host %<value>s is not one of this fabric\'s hosts; nothing was asked of the server'),
      cloud_missing: N_('The cloud %<value>s is not one of this fabric\'s clouds; nothing was attached'),
      host_group_missing: N_('The host group %<value>s is not one of this fabric\'s host groups'),
      template_missing: N_('The VM template %<value>s is not one of this fabric\'s VM templates; nothing ' \
                           'was created'),
      hardware_profile_missing: N_('The hardware profile %<value>s is not one of this fabric\'s hardware ' \
                                   'profiles; nothing was created'),
      storage_missing: N_('The storage classification %<value>s is not one of this fabric\'s storage ' \
                          'classifications; nothing was created'),
      subnet_required: N_('The VM network %<value>s leaves its addressing to the fabric and carries more ' \
                          'than one VM Subnet (or is software-defined); a VM Subnet must be named'),
      subnet_missing: N_('The VM Subnet %<value>s is not one of this fabric\'s VM Subnets; nothing was attached'),
      subnet_membership: N_('The VM Subnet %<value>s belongs to a different VM network than the adapter\'s'),
      switch_missing: N_('The logical switch %<value>s is not one of this fabric\'s logical switches'),
      switch_host: N_('The logical switch %<value>s is not deployed on the host named for placement'),
      port_classification_missing: N_('The port classification %<value>s is not one of this fabric\'s port ' \
                                      'classifications'),
      port_classification_attachment: N_('The port classification %<value>s is not attached to the logical ' \
                                         'switch named for the adapter'),
      vlan_range: N_('A manual VLAN must be a number between 1 and 4094'),
      vlan_isolation: N_('A manual 802.1Q VLAN is refused on a %<isolation>s VM network: the fabric owns ' \
                         'the VLAN there and a manual override drifts the machine out of SCVMM\'s model'),
      vlan_no_id: N_('On a VLAN-backed VM network the VLAN comes from the chosen VM Subnet; a manual VLAN ' \
                     'must carry the id the subnet rides'),
      vlan_from_subnet: N_('The manual VLAN %<value>s is not the one the subnet %<subnet>s carries'),
      vlan_subnet_unnamed: N_('On a VLAN-backed VM network a manual VLAN must name the VM Subnet it rides'),
      mac_dynamic: N_('Dynamic MAC addresses are not supported on SCVMM; static MACs are required.'),
      mac_mutual: N_('An explicit MAC address and a MAC address pool are two ways to answer the same ' \
                     'question; name one or the other'),
      mac_pool_missing: N_('The MAC address pool %<value>s is not one of this fabric\'s MAC address pools'),
      mac_pool_exhausted: N_('The MAC address pool %<value>s has no addresses left; the pool was not touched'),
      ip_pool_missing: N_('The Static IP pool %<value>s is not one of this fabric\'s Static IP pools'),
      ip_static_no_pool: N_('A Static %<family>s address needs the Static IP pool the address is granted ' \
                            'from: the type names Static but no pool was named, and the adapter would ' \
                            'silently stay dynamic. Name the pool or choose Dynamic.'),
      ip_pool_subnet_unnamed: N_('A Static IP pool requires the adapter to name the VM Subnet the pool ' \
                                 'belongs to'),
      ip_pool_subnet: N_('The Static IP pool %<value>s belongs to a different VM Subnet than the adapter\'s'),
      ip_pool_family: N_('The Static IP pool %<value>s does not answer the address family the adapter names'),
      ip_pool_exhausted: N_('The Static IP pool %<value>s has no addresses left; the pool was not touched'),
      nic_pairing: N_('The machine was created, but its NIC materialization could not prove which adapters ' \
                      'the requested grants target (the adapter count does not match the requested NICs); ' \
                      'nothing was granted and the machine stays for the operator')
    }.freeze

    protected

    # The create-path gate set: every adapter row's fabric intent, validated
    # against the cached fabric before any wire. Returns the surviving rows
    # (the destroy-marked ones never join a new machine).
    def scvmm_validate_interfaces(attr)
      interfaces = nested_attributes_for :interfaces, attr[:interfaces_attributes]
      interfaces.reject! { |iface| iface[:_destroy] == '1' || iface[:_delete] == '1' }
      cloud_ref = attr[:cloud_id].presence
      target_host = scvmm_target_host(attr)
      interfaces.each { |iface| scvmm_gate_nic(scvmm_nic_compute(iface), cloud_ref, target_host) }
      interfaces
    end

    # The fog child hashes for the compound create's -JobGroup NIC children,
    # each paired with the position of the interface row that composed it:
    # the create's chosen-MAC answers come back by child index, and the
    # write-back lands them on the rows in submission order. A network-less
    # NIC is SKIPPED, not composed: SCVMM NullReferenceExceptions on a bare
    # New-SCVirtualNetworkAdapter, and a template clone already carries its
    # own hardware. The static MAC rides a composed child — fog composes
    # -MACAddress/-MACAddressType Static from it, and a named pool rides for
    # the picker.
    def scvmm_compose_nic_children(interfaces)
      interfaces.each_with_index.filter_map do |iface, position|
        compute = scvmm_nic_compute(iface)
        child = {
          vm_network: compute[:vm_network_id].presence,
          vm_subnet: compute[:vm_subnet_id].presence,
          logical_switch: compute[:logical_switch_id].presence,
          port_classification: compute[:port_classification_id].presence,
          # The create-time VLAN rides the child — fog composes
          # -VLanEnabled $true with the id (the gate has already validated the
          # range and the isolation). A VLAN-less NIC skips the child.
          vlan_id: compute[:vlan_id].presence
        }.compact
        next unless child.any?

        mac = scvmm_nic_mac_ask(compute)
        child[:mac_address] = mac if mac
        pool = compute[:mac_address_pool_id].presence
        child[:mac_address_pool] = pool if pool
        [child, position]
      end
    end

    # Gate 1 — the VM Network exists in the fabric; a named cloud must exist
    # too. SCVMM 2025 models NO cloud↔VM-network relation (measured: no
    # property, no cmdlet, no relation table — the fabric projection's
    # vm_network_ids is a phantom null), so membership is not checkable and
    # the existence check is the whole check.
    def scvmm_gate_vm_network(compute, cloud_ref)
      ref = compute[:vm_network_id].presence
      return nil unless ref

      network = scvmm_find(scvmm_vm_networks, ref)
      raise scvmm_refusal(:network, value: ref) unless network
      return network unless cloud_ref

      cloud = scvmm_find(scvmm_clouds, cloud_ref)
      raise scvmm_refusal(:cloud_missing, value: cloud_ref) unless cloud

      network
    end

    # Gate 2 — the VM Subnet exists and belongs to the adapter's network; a
    # software-defined network, or a VLAN network carrying more than one
    # subnet, requires one.
    def scvmm_gate_vm_subnet(compute, network)
      ref = compute[:vm_subnet_id].presence
      isolation = network ? network[:isolation_type].to_s : ''
      if ref.blank?
        required = isolation == 'WindowsNetworkVirtualization' ||
                   (isolation == 'VLANNetwork' && scvmm_subnets_for(network).size > 1)
        raise scvmm_refusal(:subnet_required, value: network && network[:name]) if required

        return nil
      end

      subnet = scvmm_find(scvmm_vm_subnets, ref)
      raise scvmm_refusal(:subnet_missing, value: ref) unless subnet
      raise scvmm_refusal(:subnet_membership, value: ref) if network && !scvmm_subnet_of?(subnet, network)

      subnet
    end

    # Gate 3 — the logical switch exists (and reaches the named host), and a
    # named port classification is attached to it.
    def scvmm_gate_logical_switch(compute, target_host_id)
      logical_switch = nil
      if (ref = compute[:logical_switch_id].presence)
        logical_switch = scvmm_find(scvmm_logical_switches, ref)
        raise scvmm_refusal(:switch_missing, value: ref) unless logical_switch

        if target_host_id && scvmm_ids(logical_switch[:host_ids]).exclude?(target_host_id.to_s.downcase)
          raise scvmm_refusal(:switch_host, value: ref)
        end
      end

      return unless (pc_ref = compute[:port_classification_id].presence)

      classification = scvmm_find(scvmm_port_classifications, pc_ref)
      raise scvmm_refusal(:port_classification_missing, value: pc_ref) unless classification
      return unless logical_switch
      return if scvmm_ids(logical_switch[:port_classification_ids]).include?(classification[:id].to_s.downcase)

      raise scvmm_refusal(:port_classification_attachment, value: pc_ref)
    end

    # Gate 4 — isolation-aware VLAN: NoIsolation allows a manual 802.1Q, a
    # VLAN-backed network inherits from the chosen subnet, and a
    # software-defined/external network (or one whose isolation did not
    # answer) refuses the manual override.
    def scvmm_gate_vlan(compute, network, subnet)
      return unless compute[:vlan_enabled].present? || compute[:vlan_id].present?

      isolation = network ? network[:isolation_type].to_s : ''
      case isolation
      when 'NoIsolation' then scvmm_manual_vlan_id(compute)
      when 'VLANNetwork' then scvmm_vlan_from_subnet!(compute, subnet)
      else
        raise scvmm_refusal(:vlan_isolation, isolation: isolation.presence || 'unknown')
      end
    end

    # Gate 5 — MAC allocation: dynamic is the default, static is an explicit
    # address or a pool; the two static answers are mutually exclusive and an
    # exhausted pool refuses before the wire.
    def scvmm_gate_mac(compute)
      type = compute[:mac_address_type].to_s.strip
      raise ForemanHyperv::OperationRefused, format(_(REFUSAL[:mac_dynamic])) if type.casecmp('dynamic').zero?

      explicit = scvmm_explicit_mac(compute)
      pool = compute[:mac_address_pool_id].presence
      raise ForemanHyperv::OperationRefused, format(_(REFUSAL[:mac_mutual])) if explicit && pool
      return unless pool

      mac_pool = scvmm_find(scvmm_mac_pools, pool)
      raise scvmm_refusal(:mac_pool_missing, value: pool) unless mac_pool
      raise scvmm_refusal(:mac_pool_exhausted, value: pool) if scvmm_pool_exhausted?(mac_pool)
    end

    # Gate 6 — Static IP pools: subnet membership, address family, and
    # availability. The Foreman-IP-first grant (D7) rides the grant step,
    # which carries the NIC's own address when Foreman allocated one.
    def scvmm_gate_ip_pools(compute, subnet)
      scvmm_gate_static_family!(compute, :ipv4_address_type, :ipv4_address_pool_id, 'IPv4')
      scvmm_gate_static_family!(compute, :ipv6_address_type, :ipv6_address_pool_id, 'IPv6')
      scvmm_gate_ip_pool(compute, subnet, :ipv4_address_pool_id, false)
      scvmm_gate_ip_pool(compute, subnet, :ipv6_address_pool_id, true)
    end

    private

    def scvmm_gate_nic(compute, cloud_ref = nil, target_host_id = nil)
      network = scvmm_gate_vm_network(compute, cloud_ref)
      subnet = scvmm_gate_vm_subnet(compute, network)
      scvmm_gate_logical_switch(compute, target_host_id)
      scvmm_gate_vlan(compute, network, subnet)
      scvmm_gate_mac(compute)
      scvmm_gate_ip_pools(compute, subnet)
    end

    # The row's own Foreman answers ride the merge — the compute
    # attributes carry the form's fabric intent, and the interface's ip/ip6
    # (Foreman's addresses, the D7 grant's) and registered_mac must not drop
    # with it. The registered MAC rides strictly as :registered_mac — never
    # :mac — so a pool adapter's known MAC never trips Gate 5's mutual
    # exclusion.
    def scvmm_nic_compute(iface)
      attrs = iface[:compute_attributes]
      return iface unless attrs.is_a?(Hash)

      iface.slice(:ip, :ip6, :registered_mac).merge(attrs)
    end

    # The explicitly named host, as the fabric knows it — the switch-deployment
    # check's target. Blank (the rating resolves the host) names no target.
    def scvmm_target_host(attr)
      ref = attr[:vm_host].presence
      return nil unless ref

      host = scvmm_find(scvmm_hosts, ref)
      raise scvmm_refusal(:host_missing, value: ref) unless host

      host[:id]
    end

    # The echoed value rides Text.sanitize: a refusal reaches Foreman's
    # sprintf, and a stray % or control character in a value must not join it.
    def scvmm_refusal(key, **args)
      safe = args.transform_values { |value| ForemanHyperv::Text.sanitize(value) }
      ForemanHyperv::OperationRefused.new(format(_(REFUSAL.fetch(key)), **safe))
    end

    # A fabric section lookup by id or name (the gate is GUID-only on the
    # reference keys, but a row answered by name resolves the same).
    def scvmm_find(rows, ref)
      wanted = ref.to_s.downcase
      rows.find { |row| row[:id].to_s.downcase == wanted || row[:name].to_s.downcase == wanted }
    end

    def scvmm_ids(list)
      Array(list).map { |id| id.to_s.downcase }
    end

    def scvmm_subnets_for(network)
      scvmm_vm_subnets.select { |subnet| scvmm_subnet_of?(subnet, network) }
    end

    def scvmm_subnet_of?(subnet, network)
      subnet[:vm_network_id].to_s.casecmp(network[:id].to_s).zero?
    end

    def scvmm_manual_vlan_id(compute)
      id = compute[:vlan_id].to_i
      raise scvmm_refusal(:vlan_range) unless VLAN_RANGE.cover?(id)

      id
    end

    def scvmm_vlan_from_subnet!(compute, subnet)
      asked = compute[:vlan_id].to_i
      raise scvmm_refusal(:vlan_range) unless asked.zero? || VLAN_RANGE.cover?(asked)
      raise scvmm_refusal(:vlan_no_id) unless asked.positive?
      raise scvmm_refusal(:vlan_subnet_unnamed) unless subnet

      return if Array(subnet[:subnet_vlans]).map(&:to_i).include?(asked)

      raise scvmm_refusal(:vlan_from_subnet, value: asked, subnet: subnet[:name])
    end

    def scvmm_explicit_mac(compute)
      compute[:mac_address].presence || compute[:mac].presence
    end

    # The MAC the row asks for: an explicit address first, else Foreman's own
    # registered MAC — but a named pool IS the answer, so a registered MAC
    # never rides beside one (the picker's pick is the answer, the grant
    # registers it). The gate's explicit vocabulary stays narrower: a
    # registered MAC never trips the mutual exclusion.
    def scvmm_nic_mac_ask(compute)
      scvmm_explicit_mac(compute) ||
        (compute[:mac_address_pool_id].present? ? nil : compute[:registered_mac].presence)
    end

    def scvmm_pool_exhausted?(pool)
      available = pool[:available_addresses]
      !available.nil? && available.to_i <= 0
    end

    def scvmm_gate_ip_pool(compute, subnet, key, ipv6)
      ref = compute[key].presence
      return unless ref

      pool = scvmm_find(scvmm_ip_pools, ref)
      raise scvmm_refusal(:ip_pool_missing, value: ref) unless pool
      raise scvmm_refusal(:ip_pool_subnet_unnamed) unless subnet
      raise scvmm_refusal(:ip_pool_subnet, value: ref) unless scvmm_pool_in_subnet?(pool, subnet)
      raise scvmm_refusal(:ip_pool_family, value: ref) if scvmm_wrong_family?(pool, ipv6)
      raise scvmm_refusal(:ip_pool_exhausted, value: ref) if scvmm_pool_exhausted?(pool)
    end

    # A Static type WITHOUT a pool silently becomes dynamic — the type ask and the
    # pool answer are one decision; naming one without the other refuses.
    def scvmm_gate_static_family!(compute, type_key, pool_key, family)
      return unless compute[type_key].to_s.casecmp('static').zero?
      return if compute[pool_key].present?

      raise scvmm_refusal(:ip_static_no_pool, family: family)
    end

    def scvmm_pool_in_subnet?(pool, subnet)
      pool[:vm_subnet_id].to_s.casecmp(subnet[:id].to_s).zero?
    end

    # A pool whose family the fabric did not answer degrades to allowed —
    # the Phase 7 re-capture names the real shape; a pool that answers the
    # WRONG family is refused.
    def scvmm_wrong_family?(pool, ipv6)
      return false if pool[:is_ipv6].nil?

      pool[:is_ipv6] != ipv6
    end

    def scvmm_nic_needs_grant?(compute)
      scvmm_nic_mac_ask(compute).present? || compute[:mac_address_pool_id].presence ||
        compute[:ipv4_address_pool_id].presence || compute[:ipv6_address_pool_id].presence
    end
  end
end
