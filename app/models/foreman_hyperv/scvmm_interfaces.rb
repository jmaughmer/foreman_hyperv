# frozen_string_literal: true

module ForemanHyperv
  # The checks of an SCVMM adapter, made against the cached fabric before anything is sent.
  # Every adapter change must go through SCVMM, or its pools and its view of the machine go
  # wrong.
  module ScvmmInterfaces
    extend ActiveSupport::Concern

    # 802.1Q's bounds, the same the direct VLAN writers ride.
    VLAN_RANGE = 1..4094

    SCVMM_NIC_CHILD_KEYS = %i[vm_network_id vm_subnet_id logical_switch_id port_classification_id vlan_id].freeze

    REFUSAL = {
      network: N_('The VM network %{value} is not one of this fabric\'s VM networks; nothing was attached'),
      host_missing: N_('The host %{value} is not one of this fabric\'s hosts; nothing was asked of the server'),
      cloud_missing: N_('The cloud %{value} is not one of this fabric\'s clouds; nothing was attached'),
      host_group_missing: N_('The host group %{value} is not one of this fabric\'s host groups'),
      template_missing: N_('The VM template %{value} is not one of this fabric\'s VM templates; nothing ' \
                           'was created'),
      hardware_profile_missing: N_('The hardware profile %{value} is not one of this fabric\'s hardware ' \
                                   'profiles; nothing was created'),
      storage_missing: N_('The storage classification %{value} is not one of this fabric\'s storage ' \
                          'classifications; nothing was created'),
      subnet_required: N_('The VM network %{value} leaves its addressing to the fabric and carries more ' \
                          'than one VM Subnet (or is software-defined); a VM Subnet must be named'),
      subnet_missing: N_('The VM Subnet %{value} is not one of this fabric\'s VM Subnets; nothing was attached'),
      subnet_membership: N_('The VM Subnet %{value} belongs to a different VM network than the adapter\'s'),
      switch_missing: N_('The logical switch %{value} is not one of this fabric\'s logical switches'),
      port_classification_missing: N_('The port classification %{value} is not one of this fabric\'s port ' \
                                      'classifications'),
      vlan_range: N_('A manual VLAN must be a number between 1 and 4094'),
      vlan_isolation: N_('A manual 802.1Q VLAN is refused on a %{isolation} VM network: the fabric owns ' \
                         'the VLAN there and a manual override drifts the machine out of SCVMM\'s model'),
      vlan_no_id: N_('On a VLAN-backed VM network the VLAN comes from the chosen VM Subnet; a manual VLAN ' \
                     'must carry the id the subnet rides'),
      vlan_from_subnet: N_('The manual VLAN %{value} is not the one the subnet %{subnet} carries'),
      vlan_subnet_unnamed: N_('On a VLAN-backed VM network a manual VLAN must name the VM Subnet it rides'),
      mac_dynamic: N_('Dynamic MAC addresses are not supported on SCVMM; static MACs are required.'),
      mac_mutual: N_('An explicit MAC address and a MAC address pool are two ways to answer the same ' \
                     'question; name one or the other'),
      mac_pool_missing: N_('The MAC address pool %{value} is not one of this fabric\'s MAC address pools'),
      mac_pool_exhausted: N_('The MAC address pool %{value} has no addresses left; the pool was not touched'),
      ip_pool_missing: N_('The Static IP pool %{value} is not one of this fabric\'s Static IP pools'),
      ip_static_no_pool: N_('A Static %{family} address needs the Static IP pool the address is granted ' \
                            'from: the type names Static but no pool was named, and the adapter would ' \
                            'silently stay dynamic. Name the pool or choose Dynamic.'),
      ip_pool_subnet_unnamed: N_('A Static IP pool requires the adapter to name the VM Subnet the pool ' \
                                 'belongs to'),
      ip_pool_subnet: N_('The Static IP pool %{value} belongs to a different VM Subnet than the adapter\'s'),
      ip_pool_family: N_('The Static IP pool %{value} does not answer the address family the adapter names'),
      ip_pool_exhausted: N_('The Static IP pool %{value} has no addresses left; the pool was not touched')
    }.freeze

    protected

    # The create-path gate set: every adapter row's fabric intent, validated
    # against the cached fabric before any wire. Returns the surviving rows
    # (the destroy-marked ones never join a new machine).
    def scvmm_validate_interfaces(attr)
      interfaces = nested_attributes_for :interfaces, attr[:interfaces_attributes]
      interfaces.reject! { |iface| iface[:_destroy] == '1' || iface[:_delete] == '1' }
      cloud_ref = attr[:cloud_id].presence
      interfaces.each { |iface| scvmm_gate_nic(scvmm_nic_compute(iface), cloud_ref) }
      interfaces
    end

    # Every SCVMM adapter is static: an interface on create that names neither a MAC nor a
    # MAC pool gets the most specific non-exhausted, non-VMware pool for its placement scope.
    def scvmm_apply_default_mac_pools(interfaces, attr)
      return interfaces unless interfaces.any? { |iface| scvmm_nic_needs_default_mac_pool?(iface) }

      pool = scvmm_default_mac_pool(attr)
      return interfaces unless pool && pool[:id].present?

      interfaces.map { |iface| scvmm_with_default_mac_pool(iface, pool[:id]) }
    end

    # The adapters of a new machine, each with the position of its row, so the chosen MACs get
    # back to the right interface. A row without a network is left out: SCVMM crashes on it, and
    # a template has its own adapters.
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

    # Gate 1: the VM network and a named cloud must exist. SCVMM has no relation between the
    # two, so nothing more can be checked.
    def scvmm_gate_vm_network(compute, cloud_ref)
      ref = compute[:vm_network_id].presence
      return nil unless ref

      network = scvmm_find_fabric(scvmm_vm_networks, :vm_networks, ref)
      raise scvmm_refusal(:network, value: ref) unless network
      return network unless cloud_ref

      cloud = scvmm_find_fabric(scvmm_clouds, :clouds, cloud_ref)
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

      subnet = scvmm_find_fabric(scvmm_vm_subnets, :vm_subnets, ref)
      raise scvmm_refusal(:subnet_missing, value: ref) unless subnet
      raise scvmm_refusal(:subnet_membership, value: ref) if network && !scvmm_subnet_of?(subnet, network)

      subnet
    end

    # Gate 3 — the logical switch and the port classification exist. SCVMM
    # checks host reach and attachment during the create.
    def scvmm_gate_logical_switch(compute)
      switch = compute[:logical_switch_id].presence
      if switch && !scvmm_find_fabric(scvmm_logical_switches, :logical_switches, switch)
        raise scvmm_refusal(:switch_missing, value: switch)
      end

      classification = compute[:port_classification_id].presence
      return unless classification
      return if scvmm_find_fabric(scvmm_port_classifications, :port_classifications, classification)

      raise scvmm_refusal(:port_classification_missing, value: classification)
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

    # Gate 5 — MAC allocation: every adapter is static, from an explicit
    # address or a pool, never both. An exhausted pool refuses.
    def scvmm_gate_mac(compute)
      type = compute[:mac_address_type].to_s.strip
      raise ForemanHyperv::OperationRefused, format(_(REFUSAL[:mac_dynamic])) if type.casecmp('dynamic').zero?

      explicit = scvmm_explicit_mac(compute)
      pool = compute[:mac_address_pool_id].presence
      raise ForemanHyperv::OperationRefused, format(_(REFUSAL[:mac_mutual])) if explicit && pool
      return unless pool

      mac_pool = scvmm_find_fabric(scvmm_mac_pools, :mac_pools, pool)
      raise scvmm_refusal(:mac_pool_missing, value: pool) unless mac_pool
      raise scvmm_refusal(:mac_pool_exhausted, value: pool) if scvmm_pool_exhausted?(mac_pool)
    end

    # Gate 6 — Static IP pools: subnet membership, address family, and
    # availability. Foreman's own address is granted first, in the grant step,
    # which carries the NIC's own address when Foreman allocated one.
    def scvmm_gate_ip_pools(compute, subnet)
      scvmm_gate_static_family!(compute, :ipv4_address_type, :ipv4_address_pool_id, 'IPv4')
      scvmm_gate_static_family!(compute, :ipv6_address_type, :ipv6_address_pool_id, 'IPv6')
      scvmm_gate_ip_pool(compute, subnet, :ipv4_address_pool_id, false)
      scvmm_gate_ip_pool(compute, subnet, :ipv6_address_pool_id, true)
    end

    private

    def scvmm_gate_nic(compute, cloud_ref = nil)
      network = scvmm_gate_vm_network(compute, cloud_ref)
      subnet = scvmm_gate_vm_subnet(compute, network)
      scvmm_gate_logical_switch(compute)
      scvmm_gate_vlan(compute, network, subnet)
      scvmm_gate_mac(compute)
      scvmm_gate_ip_pools(compute, subnet)
    end

    # Adds Foreman's own addresses to the row. The registered MAC keeps its own key, so it never
    # conflicts with a MAC pool in gate 5.
    def scvmm_nic_compute(iface)
      attrs = iface[:compute_attributes]
      compute = attrs.is_a?(Hash) ? iface.slice(:ip, :ip6, :registered_mac, :stored_mac).merge(attrs) : iface
      # SCVMM reports an untagged adapter as VLAN 0, and an imported machine's form sends it back.
      compute[:vlan_id].to_s == '0' ? compute.merge(vlan_id: '') : compute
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

    # The MAC to write: the one in the form, else the one Foreman has. With a MAC pool there is
    # none, because the pool picks it.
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

      pool = scvmm_find_fabric(scvmm_ip_pools, :ip_pools, ref)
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
    # a live re-capture names the real shape; a pool that answers the
    # WRONG family is refused.
    def scvmm_wrong_family?(pool, ipv6)
      return false if pool[:is_ipv6].nil?

      pool[:is_ipv6] != ipv6
    end

    def scvmm_nic_needs_default_mac_pool?(iface)
      compute = scvmm_nic_compute(iface)
      SCVMM_NIC_CHILD_KEYS.any? { |key| compute[key].present? } &&
        scvmm_nic_mac_ask(compute).nil? && compute[:mac_address_pool_id].blank?
    end

    def scvmm_with_default_mac_pool(iface, pool_id)
      return iface unless scvmm_nic_needs_default_mac_pool?(iface)

      attrs = iface[:compute_attributes]
      return iface.merge(compute_attributes: attrs.merge(mac_address_pool_id: pool_id)) if attrs.is_a?(Hash)

      iface.merge(mac_address_pool_id: pool_id)
    end

    def scvmm_default_mac_pool(attr)
      candidates = scvmm_mac_pools.reject do |pool|
        scvmm_pool_exhausted?(pool) || pool[:name].to_s.downcase.include?('vmware')
      end
      return nil if candidates.empty?

      scvmm_target_host_group_ids(attr).each do |group_id|
        hit = candidates.find { |pool| scvmm_ids(pool[:host_group_ids]).include?(group_id) }
        return hit if hit
      end
      candidates.first
    end

    def scvmm_target_host_group_ids(attr)
      direct = scvmm_direct_host_group_ids(attr)
      return [] if direct.empty?

      (direct + scvmm_host_group_ancestors(direct)).uniq
    end

    def scvmm_direct_host_group_ids(attr)
      ids = []
      ids << attr[:host_group_id] if attr[:host_group_id].present?
      ids << scvmm_host_group_for_host(attr[:vm_host]) if attr[:vm_host].present?
      if attr[:cloud_id].present?
        cloud = scvmm_find(scvmm_clouds, attr[:cloud_id])
        ids.concat(Array(cloud[:host_group_ids])) if cloud
      end
      scvmm_ids(ids).reject(&:empty?).uniq
    end

    def scvmm_host_group_for_host(ref)
      wanted = ref.to_s.strip.downcase
      host = scvmm_hosts.find do |row|
        %i[id name fqdn computer_name].any? { |field| row[field].to_s.strip.downcase == wanted }
      end
      host && host[:host_group_id].presence
    end

    def scvmm_host_group_ancestors(group_ids)
      groups = scvmm_host_groups
      by_id = groups.index_by { |group| group[:id].to_s.downcase }
      by_path = groups.index_by { |group| group[:path].to_s.downcase }
      group_ids.flat_map { |gid| scvmm_ancestor_ids_for(by_id[gid], by_path) }
    end

    def scvmm_ancestor_ids_for(group, by_path)
      segments = group && group[:path].to_s.split('\\')
      return [] unless segments && segments.size > 1

      (segments.size - 1).downto(1).filter_map do |len|
        ancestor = by_path[segments.first(len).join('\\').downcase]
        ancestor && ancestor[:id].to_s.downcase.presence
      end
    end
  end
end
