# frozen_string_literal: true

require 'zlib'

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
        raise Foreman::Exception, _('Interface is missing access VLAN') unless compute[:access_vlan_id].to_i.positive?
      when 'Trunk'
        raise Foreman::Exception, _('Interface is missing native VLAN') unless compute[:native_vlan_id].to_i.positive?
        raise Foreman::Exception, _('Interface is missing allowed VLANs') if compute[:allowed_vlan_ids].blank?
      when 'Private'
        validate_private_vlan(compute)
      else
        raise Foreman::Exception, _('Interface has unknown VLAN mode')
      end
    end

    def validate_private_vlan(compute)
      raise Foreman::Exception, _('Interface is missing primary VLAN') unless compute[:primary_vlan_id].to_i.positive?

      if compute[:vlan_private_mode].to_s == 'Promiscuous'
        raise Foreman::Exception, _('Interface is missing secondary VLANs') if compute[:secondary_vlan_ids].blank?
      elsif !compute[:secondary_vlan_id].to_i.positive?
        raise Foreman::Exception, _('Interface is missing secondary VLAN')
      end
    end

    # A switch GUID names one node's switch; translate back to the shared name
    # so fog dials Get-VMSwitch -Name on the node the machine lives on. The
    # read rides the machine's own node: a routed create asks THAT node's
    # switches — the GUID names its fabric.
    def resolve_nic_switch(iface, switch_host = nil)
      iface ||= {}
      guid = iface[:switch_id].presence
      return iface unless guid

      shared = switches(switch_host).detect { |sw| sw.id.to_s.casecmp?(guid.to_s) }
      return iface unless shared

      iface.merge(switch_name: shared.name).except(:switch_id)
    end

    def create_interfaces(vm, attr)
      interfaces = nested_attributes_for :interfaces, attr[:interfaces_attributes]
      # Rows the UI marked for removal before the machine existed never join it.
      interfaces.reject! { |iface| iface[:_destroy] == '1' || iface[:_delete] == '1' }
      logger.debug "Creating interfaces with: #{interfaces}"
      media_boot = attr[:provision_method].to_s == 'bootdisk'
      switch_host = switch_host_for(vm)
      first_provisioned = false
      interfaces.each do |iface|
        # The VM is pre-created with one NIC regardless of given creation options, so configure that one first
        nic = first_provisioned ? nil : vm.network_adapters.first
        first_provisioned = true
        configure_created_nic(nic || vm.network_adapters.new, iface, media_boot, switch_host)
      end
      # ONE full-field read for the gate, the taken set and the walk: a
      # projected read carries no id, and the models must stay writable.
      adapters = vm.network_adapters.all
      assign_static_macs(vm, adapters) if adapters.any?(&:dynamic_mac_address_enabled)
    end

    def configure_created_nic(nic, iface, media_boot, switch_host = nil)
      apply_nic_writes(nic, resolve_nic_switch(iface.except(:identity, :ip, :ip6, :is_legacy), switch_host))
      apply_create_legacy_shape(nic, iface, media_boot)
      nic.save
    end

    def update_interfaces(vm, attr)
      interfaces = nested_attributes_for :interfaces, attr[:interfaces_attributes]
      logger.debug "Updating interfaces with: #{interfaces}"
      machine_off = vm.state == :Off
      # One read for every identity the edit carries, instead of one per NIC;
      # an edit with only brand-new NICs pays no adapter read at all.
      adapters_by_id =
        if interfaces.any? { |interface| (interface[:compute_attributes] || interface)[:identity].present? }
          vm.network_adapters.all.index_by { |nic| nic.id.to_s.downcase }
        else
          {}
        end
      interfaces.each { |interface| save_updated_interface(vm, interface, machine_off, adapters_by_id) }
    end

    def save_updated_interface(vm, interface, machine_off, adapters_by_id = {})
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
        return if interface[:_destroy] == '1'
        # An existing Foreman row without an identity is the sync's to map,
        # not the adapter's to create: an unmapped row must not grow an
        # adapter on every edit.
        return if interface[:id].present?

        nic = vm.network_adapters.new
      end
      apply_nic_writes(nic, attrs)
      apply_update_legacy_shape(nic, legacy_asked, vm, machine_off)
      nic.mac ||= interface[:mac].presence
      nic.save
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

    # New-VM's automatic generation 1 NIC is a legacy adapter, and its driver
    # (the tulip family) is gone from enterprise Linux installers: the machine
    # boots its media blind to the network. An explicit intent always wins;
    # otherwise only the boot disk converts the pre-created NIC, because it is
    # the only build whose media must see the network. The fog update composes
    # the compound for a legacy→synthetic change and the answer's identity
    # merges through the model's own save path, so this write lands on live
    # hardware.
    def apply_create_legacy_shape(nic, iface, media_boot)
      legacy_asked = explicit_legacy(iface)
      if !legacy_asked.nil?
        nic.is_legacy = legacy_asked
      elsif nic.persisted? && nic.is_legacy && media_boot
        nic.is_legacy = false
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

    # Assign static MACs from the host's administered range; the
    # populate-by-restart cycle answers only the adapters a walk could not pin.
    # The listener does not refuse a duplicated static MAC at write time — it
    # accepts the write and the collision survives as two machines answering
    # one address — so the walk dedupes against this machine's adapters, the
    # MACs the host itself answers for, and the MACs Foreman has answered for
    # the resource.
    def assign_static_macs(vm, adapters)
      bounds = hypervisor_mac_range(vm)
      if bounds.nil?
        logger.warn 'The host MAC range did not answer; new adapters take the populate-by-restart path'
        return populate_macs_by_restart(vm)
      end

      min, max = bounds
      span = max - min + 1
      taken = static_mac_taken_set(adapters, vm)
      # A name-derived start spreads machines across the whole range and keeps
      # a retried create re-walking the same ladder.
      start = Zlib.crc32(vm.name.to_s) % span
      failed = walk_unpinned_adapters(adapters, min, span, start, taken)

      return if failed.empty?

      populate_macs_by_restart(vm)
    end

    # This machine's adapters, the host's own inventory, and Foreman's
    # inventory for this resource — the three places a MAC can already be
    # spoken for.
    def static_mac_taken_set(adapters, vm)
      taken = adapters.filter_map { |nic| nic.mac_address.to_s.delete(':').upcase.presence }
      taken |= in_use_macs_on_this_host(vm)
      taken |= assigned_macs_on_this_resource
      taken
    end

    # The MACs the host itself answers for, read once over the machine's own
    # client: machines built outside Foreman stay outside Foreman's inventory,
    # and their MACs are exactly the duplicates the DB dedupe cannot see. A
    # read that fails degrades the walk to this machine plus Foreman's
    # inventory — the walk still runs.
    def in_use_macs_on_this_host(vm)
      raw = vm.service.get_vm_network_adapter(all: true, _return_fields: %i[mac_address])
      rows = raw.is_a?(Array) ? raw : [raw].compact
      rows.filter_map do |row|
        row.is_a?(Hash) ? row[:mac_address].to_s.delete(':').upcase.presence : nil
      end
    rescue StandardError => e
      logger.warn 'The host MAC inventory read failed; the walk dedupes against this machine and ' \
                  "Foreman's inventory: #{e.class}"
      []
    end

    # One walk over the range, shared across the machine's adapters: each
    # dynamic adapter takes the next address the walk offers. A taken address
    # is stepped over WITHOUT spending a wire attempt, so a block of taken MACs
    # cannot exhaust the walk; only real writes count against the cap. The
    # cursor is shared, so no two adapters receive one MAC.
    def walk_unpinned_adapters(adapters, min, span, start, taken)
      cursor = 0
      failed = []
      adapters.each do |nic|
        next unless nic.dynamic_mac_address_enabled

        attempts = 0
        pinned = false
        while cursor < span && !pinned && attempts < Hyperv::MAC_ASSIGN_ATTEMPTS
          candidate = format('%012X', min + ((start + cursor) % span))
          cursor += 1
          next if taken.include?(candidate)

          attempts += 1
          begin
            nic.dynamic_mac_address_enabled = false
            nic.mac_address = candidate
            nic.save
            taken << candidate
            pinned = true
          rescue StandardError => e
            # The host refused this candidate; the walk moves on.
            logger.warn "The Hyper-V listener refused MAC #{candidate} for a new adapter: #{e.class}"
          end
        end
        failed << nic unless pinned
      end
      failed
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

    # The MACs Foreman has already answered for machines of this resource:
    # the inventory it can see, normalized to the walk's colon-less hex.
    # A machine created outside Foreman stays outside this set — the honest
    # limit of the dedupe; the listener's own refusal would catch that one,
    # if it refused.
    def assigned_macs_on_this_resource
      Nic::Managed.joins(:host)
                  .where(hosts: { compute_resource_id: id })
                  .pluck(:mac)
                  .filter_map { |mac| mac.to_s.delete(':').upcase.presence }
    rescue ActiveRecord::StatementInvalid => e
      logger.warn "The MAC inventory read failed; the walk dedupes against this machine alone: #{e.class}"
      []
    end

    # The host's administered MAC range as integers, or nil when it does not
    # answer. A machine built on a routed node reads THAT node's own range —
    # every Hyper-V node administers its own — over the machine's own client;
    # an unreadable node report refuses the range (the populate-by-restart
    # path answers) rather than borrow a different node's bounds.
    def hypervisor_mac_range(vm = nil)
      host = vm ? mac_range_host(vm) : hypervisor
      min = host.mac_address_minimum.to_s.delete(':').upcase
      max = host.mac_address_maximum.to_s.delete(':').upcase
      return nil unless /\A\h{12}\z/.match?(min) && /\A\h{12}\z/.match?(max)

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

    # The machine's own node's host report — routed creates only: the machine's
    # client IS the target node's. The resource's own client answers the
    # endpoint's cached report.
    def mac_range_host(vm)
      service = vm_service(vm)
      return hypervisor unless service.respond_to?(:hosts) && !service.equal?(client)

      node_host(service) || service.hosts.new({})
    end

    # The target node's host report, memoized per service in the request: the
    # MAC range and the switch names both read it inside one create.
    def node_host(service)
      @node_hosts ||= {}.compare_by_identity
      @node_hosts[service] ||= service.hosts.first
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

    # The held machine's lazy switch-name translation: the read rides the
    # machine's own node — a routed create's switch GUIDs name the fabric of
    # the node the machine was built on.
    def wire_switch_name_resolver(vm)
      vm.switch_name_resolver = lambda do |guid|
        next if guid.blank?

        switches(switch_host_for(vm)).detect { |sw| sw.id.to_s.casecmp?(guid.to_s) }&.name
      end
    end
  end
end
