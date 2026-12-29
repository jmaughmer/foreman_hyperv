# frozen_string_literal: true

module ForemanHyperv
  # Checks one SCVMM adapter against the cached fabric. Every refusal comes before any call that
  # changes something on the server.
  class ScvmmNicGates
    VLAN_RANGE = 1..4094

    REFUSAL = {
      network: N_('The VM network %{value} is not one of this fabric\'s VM networks; nothing was attached'),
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
                     'must have the id of that subnet'),
      vlan_from_subnet: N_('The manual VLAN %{value} is not the one the subnet %{subnet} carries'),
      vlan_subnet_unnamed: N_('On a VLAN-backed VM network a manual VLAN needs the VM Subnet it belongs to'),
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

    # A pool whose free count the server did not answer is taken as having some.
    def self.exhausted?(pool)
      available = pool[:available_addresses]
      !available.nil? && available.to_i <= 0
    end

    def initialize(compute_resource)
      @resource = compute_resource
    end

    def check(compute, cloud_ref = nil)
      network = gate_vm_network(compute, cloud_ref)
      subnet = gate_vm_subnet(compute, network)
      gate_logical_switch(compute)
      gate_vlan(compute, network, subnet)
      gate_mac(compute)
      gate_ip_pools(compute, subnet)
    end

    private

    attr_reader :resource

    def find(section, ref)
      resource.send(:scvmm_find_fabric, resource.public_send("scvmm_#{section}"), section, ref)
    end

    # The value comes from the request, so a stray % or control character is taken out of it.
    def refusal(key, **args)
      safe = args.transform_values { |value| ForemanHyperv::Text.sanitize(value) }
      ForemanHyperv::OperationRefused.new(format(_(REFUSAL.fetch(key)), **safe))
    end

    # Gate 1: the VM network and a named cloud must exist. SCVMM has no relation between the
    # two, so nothing more can be checked.
    def gate_vm_network(compute, cloud_ref)
      ref = compute[:vm_network_id].presence
      return nil unless ref

      network = find(:vm_networks, ref)
      raise refusal(:network, value: ref) unless network
      return network unless cloud_ref

      cloud = find(:clouds, cloud_ref)
      raise resource.send(:scvmm_refusal, :cloud_missing, value: cloud_ref) unless cloud

      network
    end

    # Gate 2 — the VM Subnet exists and belongs to the adapter's network; a
    # software-defined network, or a VLAN network carrying more than one
    # subnet, requires one.
    def gate_vm_subnet(compute, network)
      ref = compute[:vm_subnet_id].presence
      isolation = network ? network[:isolation_type].to_s : ''
      if ref.blank?
        required = isolation == 'WindowsNetworkVirtualization' ||
                   (isolation == 'VLANNetwork' && subnets_for(network).size > 1)
        raise refusal(:subnet_required, value: network && network[:name]) if required

        return nil
      end

      subnet = find(:vm_subnets, ref)
      raise refusal(:subnet_missing, value: ref) unless subnet
      raise refusal(:subnet_membership, value: ref) if network && !subnet_of?(subnet, network)

      subnet
    end

    # Gate 3 — the logical switch and the port classification exist. SCVMM
    # checks host reach and attachment during the create.
    def gate_logical_switch(compute)
      switch = compute[:logical_switch_id].presence
      raise refusal(:switch_missing, value: switch) if switch && !find(:logical_switches, switch)

      classification = compute[:port_classification_id].presence
      return unless classification
      return if find(:port_classifications, classification)

      raise refusal(:port_classification_missing, value: classification)
    end

    # Gate 4 — isolation-aware VLAN: NoIsolation allows a manual 802.1Q, a
    # VLAN-backed network inherits from the chosen subnet, and a
    # software-defined/external network (or one whose isolation did not
    # answer) refuses the manual override.
    def gate_vlan(compute, network, subnet)
      return unless Foreman::Cast.to_bool(compute[:vlan_enabled]) || compute[:vlan_id].present?

      isolation = network ? network[:isolation_type].to_s : ''
      case isolation
      when 'NoIsolation' then manual_vlan_id(compute)
      when 'VLANNetwork' then vlan_from_subnet!(compute, subnet)
      else
        raise refusal(:vlan_isolation, isolation: isolation.presence || 'unknown')
      end
    end

    # Gate 5 — MAC allocation: every adapter is static, from an explicit
    # address or a pool, never both. An exhausted pool refuses.
    def gate_mac(compute)
      type = compute[:mac_address_type].to_s.strip
      raise refusal(:mac_dynamic) if type.casecmp('dynamic').zero?

      explicit = ScvmmNics.explicit_mac(compute)
      pool = compute[:mac_address_pool_id].presence
      raise refusal(:mac_mutual) if explicit && pool
      return unless pool

      mac_pool = find(:mac_pools, pool)
      raise refusal(:mac_pool_missing, value: pool) unless mac_pool
      raise refusal(:mac_pool_exhausted, value: pool) if self.class.exhausted?(mac_pool)
    end

    # Gate 6 — Static IP pools: subnet membership, address family, and
    # availability. Foreman's own address is granted first, in the grant step,
    # which carries the NIC's own address when Foreman allocated one.
    def gate_ip_pools(compute, subnet)
      gate_static_family!(compute, :ipv4_address_type, :ipv4_address_pool_id, 'IPv4')
      gate_static_family!(compute, :ipv6_address_type, :ipv6_address_pool_id, 'IPv6')
      gate_ip_pool(compute, subnet, :ipv4_address_pool_id, false)
      gate_ip_pool(compute, subnet, :ipv6_address_pool_id, true)
    end

    def subnets_for(network)
      resource.scvmm_vm_subnets.select { |subnet| subnet_of?(subnet, network) }
    end

    def subnet_of?(subnet, network)
      subnet[:vm_network_id].to_s.casecmp(network[:id].to_s).zero?
    end

    # The id as a whole number, 0 for none.
    def asked_vlan_id(compute)
      text = compute[:vlan_id].to_s.strip
      raise refusal(:vlan_range) unless text.match?(/\A\d*\z/)

      text.to_i
    end

    def manual_vlan_id(compute)
      id = asked_vlan_id(compute)
      raise refusal(:vlan_range) unless VLAN_RANGE.cover?(id)

      id
    end

    def vlan_from_subnet!(compute, subnet)
      asked = asked_vlan_id(compute)
      raise refusal(:vlan_range) unless asked.zero? || VLAN_RANGE.cover?(asked)
      raise refusal(:vlan_no_id) unless asked.positive?
      raise refusal(:vlan_subnet_unnamed) unless subnet

      return if Array(subnet[:subnet_vlans]).map(&:to_i).include?(asked)

      raise refusal(:vlan_from_subnet, value: asked, subnet: subnet[:name])
    end

    def gate_ip_pool(compute, subnet, key, ipv6)
      ref = compute[key].presence
      return unless ref

      pool = find(:ip_pools, ref)
      raise refusal(:ip_pool_missing, value: ref) unless pool
      raise refusal(:ip_pool_subnet_unnamed) unless subnet
      raise refusal(:ip_pool_subnet, value: ref) unless pool_in_subnet?(pool, subnet)
      raise refusal(:ip_pool_family, value: ref) if wrong_family?(pool, ipv6)
      raise refusal(:ip_pool_exhausted, value: ref) if self.class.exhausted?(pool)
    end

    # A Static type WITHOUT a pool silently becomes dynamic — the type ask and the
    # pool answer are one decision; naming one without the other refuses.
    def gate_static_family!(compute, type_key, pool_key, family)
      return unless compute[type_key].to_s.casecmp('static').zero?
      return if compute[pool_key].present?

      raise refusal(:ip_static_no_pool, family: family)
    end

    def pool_in_subnet?(pool, subnet)
      pool[:vm_subnet_id].to_s.casecmp(subnet[:id].to_s).zero?
    end

    # A pool whose family the fabric did not answer degrades to allowed —
    # a live re-capture names the real shape; a pool that answers the
    # WRONG family is refused.
    def wrong_family?(pool, ipv6)
      return false if pool[:is_ipv6].nil?

      pool[:is_ipv6] != ipv6
    end
  end
end
