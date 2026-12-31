# frozen_string_literal: true

module ForemanHyperv
  # The network adapters of an SCVMM machine: checked, composed for a create, turned into edits,
  # and copied back to the host. The resource gives the cached fabric.
  class ScvmmNics
    # A row's settings with Foreman's own addresses added. The registered MAC keeps its own key, so
    # it does not count as an explicit MAC beside a MAC pool.
    def self.settings(iface)
      attrs = iface[:compute_attributes]
      compute = attrs.is_a?(Hash) ? iface.slice(:ip, :ip6, :registered_mac, :stored_mac).merge(attrs) : iface
      # SCVMM reports an untagged adapter as VLAN 0, and an imported machine's form sends it back.
      compute[:vlan_id].to_s == '0' ? compute.merge(vlan_id: '') : compute
    end

    def self.explicit_mac(compute)
      compute[:mac_address].presence || compute[:mac].presence
    end

    # The MAC to write: the one in the form, else the one Foreman has. With a MAC pool there is
    # none, because the pool picks it.
    def self.mac_ask(compute)
      explicit_mac(compute) ||
        (compute[:mac_address_pool_id].present? ? nil : compute[:registered_mac].presence)
    end

    def initialize(compute_resource)
      @resource = compute_resource
    end

    # The rows of a new machine, checked before anything is sent, with a default MAC pool where a
    # row names neither a MAC nor a pool. A row marked for removal is left out.
    def create_rows(interfaces, attr)
      rows = interfaces.reject { |iface| resource.send(:scvmm_marked_for_removal?, iface) }
      rows.each { |iface| gates.check(self.class.settings(iface), attr[:cloud_id].presence) }
      pools.apply_default(rows, attr)
    end

    # The adapters of a new machine, each with the position of its row, so the chosen MACs get
    # back to the right interface. A row without a network is left out: SCVMM crashes on it, and
    # a template has its own adapters.
    def create_children(interfaces)
      interfaces.each_with_index.filter_map do |iface, position|
        compute = self.class.settings(iface)
        child = {
          vm_network: compute[:vm_network_id].presence,
          vm_subnet: compute[:vm_subnet_id].presence,
          logical_switch: compute[:logical_switch_id].presence,
          port_classification: compute[:port_classification_id].presence,
          vlan_id: create_vlan_id(compute)
        }.compact
        next unless child.any?

        mac = self.class.mac_ask(compute)
        child[:mac_address] = mac if mac
        pool = compute[:mac_address_pool_id].presence
        child[:mac_address_pool] = pool if pool
        [child, position]
      end
    end

    def macs_to_avoid(children)
      pools.known_macs(children)
    end

    # The MACs SCVMM picked, each with the position of the row it belongs to.
    def planned_macs(chosen, interfaces)
      pairs = create_children(interfaces)
      Array(chosen).filter_map do |entry|
        position = pairs[entry[:index].to_i]&.last
        next unless position

        { index: entry[:index], mac_address: entry[:mac_address],
          mac_address_pool_id: entry[:mac_address_pool_id], nic_position: position }
      end
    end

    # The rows with the MACs SCVMM picked, so the finish finds each adapter by its address.
    def with_chosen_macs(interfaces, planned)
      macs = planned.to_h { |entry| [entry[:nic_position], entry[:mac_address]] }
      interfaces.each_with_index.map do |iface, position|
        macs[position] ? iface.merge(chosen_mac: macs[position]) : iface
      end
    end

    # The pool for adapters that a template or a hardware profile brings itself.
    def default_mac_pool(attr)
      return nil if attr.values_at(:vm_template_id, :hardware_profile_id).all?(&:blank?)

      pools.default_pool(attr)&.dig(:id).presence
    end

    # The add, change and remove rows of an edit. +adapters+ are the adapters the machine has now.
    def edits(vm, interfaces, adapters)
      ScvmmNicEdits.new(resource, gates).rows(vm, interfaces, adapters)
    end

    # Copies what the finished machine has onto the host's interfaces.
    def reconcile(host, result)
      return nil unless host

      adapters = Array(result[:network_adapters])
      return nil if adapters.empty?

      nics = host.interfaces.select(&:physical?)
      if nics.empty?
        warn_log "the machine carries #{adapters.size} adapter(s) but the host has none"
        return nil
      end

      nics.zip(adapters_for(nics, adapters)).each do |nic, adapter|
        next unless adapter

        kept = (nic.compute_attributes || {}).except('mac_address')
        nic.compute_attributes = kept.merge('identity' => adapter[:id].to_s)
        mac = FogExtensions::Hyperv::NetworkAdapter.normalize_mac(adapter[:mac_address])
        nic.mac = mac if mac
        nic.save!
      end
      return nil if adapters.size == nics.size

      warn_log "#{adapters.size} adapter(s) != #{nics.size} interface(s); extras unmapped"
    end

    private

    attr_reader :resource

    # The adapter of each interface: the one with its MAC, else the next one left. A template can
    # put its own adapter before the requested ones, so the order alone is not enough.
    def adapters_for(nics, adapters)
      left = adapters.dup
      by_mac = nics.map do |nic|
        mac = FogExtensions::Hyperv::NetworkAdapter.normalize_mac(nic.mac)
        hit = mac && left.index { |row| FogExtensions::Hyperv::NetworkAdapter.normalize_mac(row[:mac_address]) == mac }
        left.delete_at(hit) if hit
      end
      by_mac.map { |adapter| adapter || left.shift }
    end

    # The id alone turns the VLAN on, so a row that turns it off sends no id.
    def create_vlan_id(compute)
      flag = compute[:vlan_enabled].to_s
      compute[:vlan_id].presence if flag.empty? || Foreman::Cast.to_bool(flag)
    end

    def warn_log(message)
      resource.logger.warn "Hyperv #{resource.name}: #{message}"
    end

    def gates
      @gates ||= ScvmmNicGates.new(resource)
    end

    def pools
      @pools ||= ScvmmMacPoolChoice.new(resource)
    end
  end
end
