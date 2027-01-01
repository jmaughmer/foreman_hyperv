# frozen_string_literal: true

module ForemanHyperv
  # Which MAC pool a new SCVMM adapter takes its address from, and which addresses of the
  # chosen pools Foreman already uses.
  class ScvmmMacPoolChoice
    NIC_KEYS = %i[vm_network_id vm_subnet_id logical_switch_id port_classification_id vlan_id].freeze

    def initialize(compute_resource)
      @resource = compute_resource
    end

    # Every SCVMM adapter is static: an interface on create that names neither a MAC nor a
    # MAC pool gets the most specific non-exhausted, non-VMware pool for its placement scope.
    def apply_default(interfaces, attr)
      return interfaces unless interfaces.any? { |iface| needs_default?(iface) }

      pool = default_pool(attr)
      return interfaces unless pool && pool[:id].present?

      interfaces.map { |iface| with_default(iface, pool[:id]) }
    end

    # The MACs Foreman stores inside the ranges of the pools these adapters use.
    def known_macs(rows)
      refs = rows.filter_map { |row| row[:mac_address_pool] }.uniq
      return [] if refs.empty?

      rel = Nic::Base.where.not(mac: [nil, ''])
      macs = (rel.respond_to?(:distinct) ? rel.distinct : rel).pluck(:mac).uniq.filter_map do |mac|
        FogExtensions::Hyperv::NetworkAdapter.normalize_mac(mac)
      end
      ranges = refs.map { |ref| pool_range(ref) }
      return macs if ranges.any?(&:nil?)

      macs.select do |mac|
        address = mac.delete(':').hex
        ranges.any? { |range| range.cover?(address) }
      end
    end

    # The best pool for the placement of this create, or nil when no pool is usable.
    def default_pool(attr)
      candidates = resource.scvmm_mac_pools.reject do |pool|
        ScvmmNicGates.exhausted?(pool) || pool[:name].to_s.downcase.include?('vmware')
      end
      return nil if candidates.empty?

      target_host_group_ids(attr).each do |group_id|
        hit = candidates.find { |pool| resource.send(:scvmm_ids, pool[:host_group_ids]).include?(group_id) }
        return hit if hit
      end
      candidates.first
    end

    private

    attr_reader :resource

    def needs_default?(iface)
      compute = ScvmmNics.settings(iface)
      NIC_KEYS.any? { |key| compute[key].present? } &&
        ScvmmNics.mac_ask(compute).nil? && compute[:mac_address_pool_id].blank?
    end

    def with_default(iface, pool_id)
      return iface unless needs_default?(iface)

      attrs = iface[:compute_attributes]
      return iface.merge(compute_attributes: attrs.merge(mac_address_pool_id: pool_id)) if attrs.is_a?(Hash)

      iface.merge(mac_address_pool_id: pool_id)
    end

    def pool_range(ref)
      pool = resource.send(:scvmm_find_fabric, resource.scvmm_mac_pools, :mac_pools, ref) || {}
      first, last = pool.values_at(:mac_address_range_start, :mac_address_range_end).map { |mac| mac.to_s.delete(':-') }
      first.hex..last.hex unless first.empty? || last.empty?
    end

    def target_host_group_ids(attr)
      direct = direct_host_group_ids(attr)
      return [] if direct.empty?

      (direct + host_group_ancestors(direct)).uniq
    end

    def direct_host_group_ids(attr)
      ids = []
      ids << attr[:host_group_id] if attr[:host_group_id].present?
      ids << host_group_for_host(attr[:vm_host]) if attr[:vm_host].present?
      if attr[:cloud_id].present?
        cloud = resource.send(:scvmm_find, resource.scvmm_clouds, attr[:cloud_id])
        ids.concat(Array(cloud[:host_group_ids])) if cloud
      end
      resource.send(:scvmm_ids, ids).reject(&:empty?).uniq
    end

    def host_group_for_host(ref)
      wanted = ref.to_s.strip.downcase
      host = resource.scvmm_hosts.find do |row|
        %i[id name fqdn computer_name].any? { |field| row[field].to_s.strip.downcase == wanted }
      end
      host && host[:host_group_id].presence
    end

    def host_group_ancestors(group_ids)
      groups = resource.scvmm_host_groups
      by_id = groups.index_by { |group| group[:id].to_s.downcase }
      by_path = groups.index_by { |group| group[:path].to_s.downcase }
      group_ids.flat_map { |gid| ancestor_ids_for(by_id[gid], by_path) }
    end

    def ancestor_ids_for(group, by_path)
      segments = group && group[:path].to_s.split('\\')
      return [] unless segments && segments.size > 1

      (segments.size - 1).downto(1).filter_map do |len|
        ancestor = by_path[segments.first(len).join('\\').downcase]
        ancestor && ancestor[:id].to_s.downcase.presence
      end
    end
  end
end
