# frozen_string_literal: true

module ForemanHyperv
  # The NIC family: the create/update validation gates, the switch
  # resolution, the write application (create, update, legacy shape), and
  # the static-MAC walk with its populate-by-restart fallback.
  module VMInterfaces
    extend ActiveSupport::Concern

    protected

    def validate_interfaces(attr)
      interfaces = nested_attributes_for :interfaces, attr[:interfaces_attributes]
      interfaces.reject! { |iface| iface[:_destroy] == '1' }
      interfaces.each do |iface|
        compute = iface[:compute_attributes] || iface
        validate_interface_legacy_shape(compute, attr[:generation])
        validate_interface_vlan(compute)
      end
    end

    def validate_interface_legacy_shape(compute, generation)
      return unless explicit_legacy(compute) && %w[2 UEFI].include?(generation.to_s)

      raise Foreman::Exception, _('A generation 2 virtual machine cannot carry a legacy network adapter')
    end

    def validate_interface_vlan(compute)
      # A NIC that never spoke VLAN carries no VLAN intent: nothing to verify.
      case compute[:vlan_operation_mode].to_s
      when '', 'Untagged' then nil
      when 'Access'
        validate_vlan_id(compute[:access_vlan_id], _('Interface is missing access VLAN'))
      when 'Trunk'
        validate_vlan_id(compute[:native_vlan_id], _('Interface is missing native VLAN'))
        validate_vlan_list(compute[:allowed_vlan_ids], _('Interface is missing allowed VLANs'))
      when 'Private'
        validate_private_vlan(compute)
      else
        raise Foreman::Exception, _('Interface has unknown VLAN mode')
      end
    end

    # fog can set Private mode only on an adapter that already exists.
    def refuse_private_vlan_on_create(attr)
      rows = nested_attributes_for :interfaces, attr[:interfaces_attributes]
      rows = rows.reject do |iface|
        ActiveModel::Type::Boolean.new.cast(iface[:_destroy]) == true || iface[:_delete].to_s == '1'
      end
      return if rows.none? { |iface| (iface[:compute_attributes] || iface)[:vlan_operation_mode].to_s == 'Private' }

      raise Foreman::Exception,
            _('Private VLAN mode can be set only on an existing virtual machine. ' \
              'Create the machine first, then edit it.')
    end

    def validate_private_vlan(compute)
      validate_vlan_id(compute[:primary_vlan_id], _('Interface is missing primary VLAN'))

      if compute[:vlan_private_mode].to_s == 'Promiscuous'
        validate_vlan_list(compute[:secondary_vlan_ids], _('Interface is missing secondary VLANs'))
      else
        validate_vlan_id(compute[:secondary_vlan_id], _('Interface is missing secondary VLAN'))
      end
    end

    def validate_vlan_list(value, missing)
      raise Foreman::Exception, missing if FogExtensions::Hyperv::NetworkAdapter.parse_vlan_list(value).empty?
    end

    # An edit writes both lists of a row in every mode, and a bad one stops it halfway.
    def refuse_bad_vlan_lists(attr)
      rows = nested_attributes_for :interfaces, attr[:interfaces_attributes]
      rows.reject { |iface| iface[:_destroy] == '1' }.each do |iface|
        (iface[:compute_attributes] || iface).values_at(:allowed_vlan_ids, :secondary_vlan_ids).each do |list|
          FogExtensions::Hyperv::NetworkAdapter.parse_vlan_list(list)
        end
      end
    end

    # Zero is how an adapter without a VLAN reads, so it counts as missing.
    def validate_vlan_id(value, missing)
      text = value.to_s.strip
      raise Foreman::Exception, missing if text.empty? || text == '0'
      return if text.match?(/\A\d+\z/) && FogExtensions::Hyperv::NetworkAdapter::VLAN_RANGE.cover?(text.to_i)

      raise Foreman::Exception,
            format(_('A VLAN ID must be a whole number from 1 to 4094, not %{id}'), id: sanitize_text(text))
    end

    # Each node has its own id for a switch of the same name. The form sends the id of the
    # endpoint, so that listing is asked first and then the node.
    def resolve_nic_switch(iface, switch_host = nil)
      iface ||= {}
      guid = iface[:switch_id].presence
      return iface unless guid

      name = switch_name_for(guid, switch_host)
      return iface unless name

      iface.merge(switch_name: name).except(:switch_id)
    end

    def switch_name_for(guid, switch_host = nil)
      guid = guid.to_s
      return nil if guid.strip.empty?

      named = endpoint_switch_list&.find { |sw| sw[:id].to_s.casecmp?(guid) }&.fetch(:name)
      named ||= switches(switch_host).detect { |sw| sw.id.to_s.casecmp?(guid) }&.name if switch_host
      named
    end

    def update_interfaces(vm, attr)
      interfaces = nested_attributes_for :interfaces, attr[:interfaces_attributes]
      logger.debug { "Updating interfaces with: #{interfaces}" }
      machine_off = vm.state == :Off
      # One read for every identity the edit carries, instead of one per NIC;
      # an edit with only brand-new NICs pays no adapter read at all.
      adapters_by_id =
        if interfaces.any? { |interface| (interface[:compute_attributes] || interface)[:identity].present? }
          vm.network_adapters.all.index_by { |nic| nic.id.to_s.downcase }
        else
          {}
        end
      macs = macs_for_added_interfaces(vm, interfaces)
      interfaces.each do |interface|
        save_updated_interface(vm, interface, machine_off, adapters_by_id, added_mac: macs[interface])
      end
    end

    # The MAC of every adapter that this edit adds, by row. The restart that a create falls
    # back to would stop a machine in use, so an edit without a free MAC is refused.
    def macs_for_added_interfaces(vm, interfaces)
      added = interfaces.select { |interface| adds_adapter?(interface) }
      return {}.compare_by_identity if added.empty?

      asked = interfaces.map { |interface| registered_mac(interface) }
      macs = preassign_static_macs(added, vm_service(vm) || client, vm.name, also_taken: asked)
      if macs.any?(&:nil?)
        raise ForemanHyperv::OperationRefused,
              _('No free MAC address was found for the new network adapter, so it was not added. ' \
                'Enter a MAC address and try again.')
      end
      added.zip(macs).each_with_object({}.compare_by_identity) { |(row, mac), map| map[row] = mac }
    end

    # An existing Foreman row without an identity is the sync's to map, not the
    # adapter's to create: an unmapped row must not grow an adapter on every edit.
    def adds_adapter?(interface)
      compute = interface[:compute_attributes] || interface
      compute[:identity].blank? && interface[:id].blank? && interface[:_destroy] != '1'
    end

    def save_updated_interface(vm, interface, machine_off, adapters_by_id = {}, added_mac: nil)
      # The flat API payload carries the NIC keys at the top level; the form
      # nests the provider's under compute_attributes. Both are the intent.
      compute = resolve_nic_switch(interface[:compute_attributes] || interface, switch_host_for(vm))
      legacy_asked = explicit_legacy(compute)
      attrs = compute.except(:is_legacy)
      if attrs[:identity].present?
        # The listing is the fast path; the per-NIC get stays the contract
        # for an identity the listing does not carry.
        nic = adapters_by_id[attrs[:identity].to_s.downcase] || vm.network_adapters.get(attrs[:identity])
        return nic.destroy if interface[:_destroy] == '1'
      else
        return unless adds_adapter?(interface)

        nic = vm.network_adapters.new
      end
      apply_nic_writes(nic, attrs)
      apply_update_legacy_shape(nic, legacy_asked, vm, machine_off)
      added_mac ? nic.mac = added_mac : write_registered_mac(nic, interface[:mac])
      nic.save
    end

    # The adapter always has the MAC that Foreman has. An equal one is not written:
    # Hyper-V refuses any MAC write while the machine runs.
    def write_registered_mac(nic, mac)
      asked = FogExtensions::Hyperv::NetworkAdapter.normalize_mac(mac)
      nic.mac = mac if asked && asked != FogExtensions::Hyperv::NetworkAdapter.normalize_mac(nic.mac)
    end

    # Only an answer that actually carries an intent: a key absent or blank
    # means "the caller never spoke about the shape", not "synthetic".
    def explicit_legacy(iface)
      return nil unless iface.key?(:is_legacy)

      raw = iface[:is_legacy]
      return nil if raw.nil? || raw.to_s.strip.empty?

      Foreman::Cast.to_bool(raw)
    end

    def apply_nic_writes(nic, attrs)
      # attrs arrives resolved (callers run resolve_nic_switch first): the
      # switch identity is a name by the time it gets written.
      attrs.each do |k, v|
        # The form and the API carry Foreman's own NIC keys (identifier,
        # subnet_id, managed, …) beside fog's: only the setters the adapter
        # answers are written — the rest are not this object's to set.
        next unless nic.respond_to?(:"#{k}=")

        nic.send(:"#{k}=", v.is_a?(FalseClass) ? false : v.presence)
      end
    end

    def apply_update_legacy_shape(nic, legacy_asked, vm, machine_off)
      return if legacy_asked.nil?

      if legacy_asked && nic.persisted? && nic.is_legacy != true
        raise ForemanHyperv::OperationRefused,
              _('Changing an existing synthetic network adapter to a legacy network adapter is not supported')
      end
      if legacy_asked && !nic.persisted? && vm.generation == :UEFI
        raise ForemanHyperv::OperationRefused,
              _('A generation 2 virtual machine cannot carry a legacy network adapter')
      end
      if !legacy_asked && nic.persisted? && nic.is_legacy && !machine_off
        raise ForemanHyperv::OperationRefused,
              _('Converting a legacy network adapter to a synthetic one needs the virtual machine to be off')
      end

      nic.is_legacy = legacy_asked
    end

    # Gives adapters a static MAC from the host's range. Hyper-V accepts a duplicate MAC, so
    # addresses of this machine, of the host and of this resource in Foreman are skipped.
    def assign_static_macs(vm, adapters)
      bounds = host_mac_range(vm_service(vm))
      if bounds.nil?
        logger.warn 'The host MAC range did not answer; new adapters take the populate-by-restart path'
        return populate_macs_by_restart(vm)
      end

      taken = adapters.map(&:mac_address) + mac_inventory_on(vm.service) + assigned_macs_on_this_resource
      allocator = MacAllocator.new(bounds, taken: taken, seed: vm.name, claims: MacClaims.new(logger))
      unplaced = adapters.select(&:dynamic_mac_address_enabled).reject { |nic| pin_static_mac(nic, allocator) }
      populate_macs_by_restart(vm) if unplaced.any?
    end

    # Used addresses are skipped without a write, so only refused writes count
    # against the limit.
    def pin_static_mac(nic, allocator)
      Hyperv::MAC_ASSIGN_ATTEMPTS.times do
        candidate = allocator.next_free
        return false unless candidate

        begin
          nic.dynamic_mac_address_enabled = false
          nic.mac_address = candidate
          nic.save
          return true
        rescue StandardError => e
          logger.warn "The Hyper-V listener refused MAC #{candidate} for a new adapter: #{e.class}"
        end
      end
      false
    end

    # The MACs in use on a host, read once; they include machines that Foreman does not know.
    # When the read fails, only the other lists are used.
    def mac_inventory_on(service)
      raw = service.get_vm_network_adapter(all: true, _return_fields: %i[mac_address])
      rows = raw.is_a?(Array) ? raw : [raw].compact
      rows.filter_map { |row| row[:mac_address] if row.is_a?(Hash) }
    rescue StandardError => e
      logger.warn 'The host MAC inventory read failed; the walk dedupes against this machine and ' \
                  "Foreman's inventory: #{e.class}"
      []
    end

    # Fallback: run the machine once so the hypervisor populates dynamic MACs, then pin them.
    def populate_macs_by_restart(vm)
      vm.start
      vm.stop turn_off: true

      vm.network_adapters.reload.each do |nic|
        nic.dynamic_mac_address_enabled = false
        nic.save if nic.dirty?
      end
    end

    # The MACs Foreman holds for machines of this resource.
    def assigned_macs_on_this_resource
      Nic::Managed.joins(:host)
                  .where(hosts: { compute_resource_id: id })
                  .pluck(:mac)
    rescue ActiveRecord::StatementInvalid => e
      logger.warn "The MAC inventory read failed; the walk dedupes against this machine alone: #{e.class}"
      []
    end

    # The MAC range of the host behind +service+ as integers, or nil when it does not
    # answer. Every Hyper-V node has its own range, so a routed machine never takes the
    # range of another node.
    def host_mac_range(service)
      host = if service.respond_to?(:hosts) && !service.equal?(client)
               node_host(service) || service.hosts.new({})
             else
               hypervisor
             end
      min, max = [host.mac_address_minimum, host.mac_address_maximum].map { |mac| mac.to_s.delete(':') }
      return nil unless [min, max].all?(/\A\h{12}\z/)

      bounds = [min.to_i(16), max.to_i(16)]
      bounds if bounds[0] <= bounds[1]
    rescue StandardError => e
      logger.warn "The host MAC range read failed: #{e.class}"
      nil
    end

    # The service that built this machine, when it names one: a stand-in or a
    # proxy carries no service, and those answer at the endpoint's own rung.
    def vm_service(vm)
      vm.service if vm.respond_to?(:service)
    end

    # The host report of a node, or nil when it cannot be read.
    def node_host(service)
      remember_node_host(service)
    rescue StandardError
      nil
    end

    # The host answering the machine's switch names; nil is the endpoint's own
    # first node — the default read.
    def switch_host_for(vm)
      service = vm_service(vm)
      return nil unless service.respond_to?(:hosts) && !service.equal?(client)

      node_host(service)
    end

    def wire_switch_name_resolver(vm)
      vm.switch_name_resolver = ->(guid) { switch_name_for(guid, switch_host_for(vm)) }
    end
  end
end
