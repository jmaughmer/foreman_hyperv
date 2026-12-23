# frozen_string_literal: true

module ForemanHyperv
  module HostManagedExtensions
    extend ActiveSupport::Concern

    def update(attributes = {})
      hyperv_add_attributes(attributes) if provider == 'Hyper-V' && hyperv_machine_edit?(attributes)

      super
    end

    # The REST update assigns through `attributes=` (ActiveModel's alias), never
    # `update`, so the copy above never runs on the API path — change-detect
    # compares an empty compute side and the edit seam's refusal stays
    # unreachable. `!new_record?` keeps the certified create path unchanged.
    def attributes=(new_attributes)
      saved_host = provider == 'Hyper-V' && !new_record?
      hyperv_add_attributes(new_attributes) if saved_host && hyperv_machine_edit?(new_attributes)

      super
    end

    # Foreman core names this hook camelCase; renaming would orphan the override.
    # rubocop:disable-next Naming/MethodName
    def setComputeUpdate
      # Foreman refuses this too, but only after the adapter is gone.
      if provider == 'Hyper-V' && hyperv_required_interface_removed?
        return failure(_('The primary or provisioning interface of a managed host cannot be removed'))
      end

      ret = super
      return ret unless ret && provider == 'Hyper-V'

      scvmm_keep_written_macs(ret)
      hyperv_sync_interfaces
      true
    rescue StandardError => e
      # failure(...) answers false, and false IS this method's answer on
      # exception: orchestration rolls back instead of committing the next
      # task on an update that never finished.
      failure format(_('Failed to update a compute %{compute_resource} instance %{name}: %{e}'),
                     compute_resource: compute_resource, name: name, e: e), e
    end

    # SCVMM creates are asynchronous: while the job runs the machine is
    # UnderCreation, so core's sync NIC match and power-on defer to the job
    # wait. Direct/synchronous/reloaded shapes take super untouched.
    def match_macs_to_nics(*args)
      return super unless scvmm_async_nic_deferral?

      scvmm_write_back_chosen_macs
      logger.info "Deferring NIC matching for #{name}: the SCVMM create job is still running"
      true
    end

    # The MACs SCVMM chose are saved while the job still runs, so TFTP, DHCP and PXE are written
    # with them. The rows come back in the order the interfaces were sent.
    def scvmm_write_back_chosen_macs
      chosen = Array(vm.scvmm_planned_macs)
      return if chosen.empty?

      nics = interfaces.select(&:physical?)
      chosen.each do |entry|
        nic = nics[entry[:nic_position].to_i]
        mac = FogExtensions::Hyperv::NetworkAdapter.normalize_mac(entry[:mac_address])
        next unless nic && mac
        next if FogExtensions::Hyperv::NetworkAdapter.normalize_mac(nic.mac) == mac

        nic.mac = mac
        nic.reset_dhcp_record_cache if nic.respond_to?(:reset_dhcp_record_cache)
        nic.save! unless nic.respond_to?(:new_record?) && nic.new_record?
      end
    end

    # rubocop:disable-next Naming/MethodName
    def setComputePowerUp
      return super unless scvmm_async_power_deferral?

      logger.info "Deferring power-on for #{name}: the SCVMM job wait owns it"
      true
    end

    # Light mode renders bootdisk templates, so the ISO holds only what boots. It must be
    # chosen: automatic firmware is BIOS here, and such an ISO does not boot on BIOS.
    def bootdisk_generate_iso_image
      return super unless provider == 'Hyper-V' && bootdisk_media_mode == 'light'
      return super unless build? && provisioning_template(kind: :PXELinux) && provisioning_template(kind: :PXEGrub2)

      logger.info "Generating LIGHT boot disk config image for #{name}: the machine fetches its kernel"
      ForemanBootdisk::ISOGenerator.generate(
        isolinux: ForemanBootdisk::ISOGenerator.render_template(self, :PXELinux, ForemanBootdisk::Scope::Bootdisk),
        grub: ForemanBootdisk::ISOGenerator.render_template(self, :PXEGrub2, ForemanBootdisk::Scope::Bootdisk),
        dir: Dir.tmpdir
      ) do |image|
        FileUtils.mv image, bootdisk_isofile
      end
    end

    # 'light' is always explicit; the default is the full disk.
    def bootdisk_media_mode
      mode = compute_attributes&.with_indifferent_access&.dig(:bootdisk_mode).to_s.strip.downcase
      %w[light full].include?(mode) ? mode : 'full'
    end

    # Whether a call of Foreman's interface API concerns an adapter of this machine.
    def hyperv_interface_call?(row)
      return false unless provider == 'Hyper-V' && uuid.present? && hyperv_adapter_row?(row)

      row['id'].blank? || row['compute_attributes'].present? || hyperv_adapter_edit?(row)
    end

    # The id of the adapter on the machine that already has this MAC address.
    def hyperv_adapter_id(mac)
      wanted = FogExtensions::Hyperv::NetworkAdapter.normalize_mac(mac)
      compute_object&.interfaces.to_a.find { |adapter| adapter.mac == wanted }&.id if wanted
    end

    private

    def hyperv_required_interface_removed?
      managed? && interfaces.any? { |nic| nic.marked_for_destruction? && (nic.primary? || nic.provision?) }
    end

    # The deferral gate: an SCVMM-mode create whose job has not finished. The
    # job id rides the transient create-answer fog object core reuses throughout.
    def scvmm_async_nic_deferral?
      provider == 'Hyper-V' && compute_resource&.scvmm_management? &&
        vm.present? && vm.scvmm_job_id.present?
    end

    # Bootdisk creates pass start_after: false to ScvmmJobWait and rely on
    # core's setComputePowerUp (or BootdiskPull's deferred power step) after
    # the ISO attaches — deferring it here would leave the machine off.
    def scvmm_async_power_deferral?
      scvmm_async_nic_deferral? && provision_method.to_s != 'bootdisk'
    end

    # SCVMM picks the MAC of an adapter that takes one from a pool, and the adapter's
    # own field can name one. Foreman stores every address that the save wrote.
    def scvmm_keep_written_macs(machine)
      written = machine.respond_to?(:scvmm_written_adapters) ? Array(machine.scvmm_written_adapters) : []
      written.each do |adapter|
        mac = FogExtensions::Hyperv::NetworkAdapter.normalize_mac(adapter[:mac_address])
        nic = scvmm_nic_for(adapter, mac)
        next unless nic

        # The address field is answered. A pool stays only if it gave this address.
        answered = adapter[:from_pool] ? %w[mac_address] : %w[mac_address mac_address_pool_id]
        kept = (nic.compute_attributes || {}).except(*answered)
        nic.compute_attributes = kept.merge('identity' => adapter[:id].to_s)
        nic.mac = mac if mac
        nic.reset_dhcp_record_cache if nic.respond_to?(:reset_dhcp_record_cache)
        nic.save!
      end
    end

    # A changed adapter is known by its id. An added one is a new interface without
    # an id: the one with its MAC, else the first that still needs a MAC.
    def scvmm_nic_for(adapter, mac)
      identity = ->(nic) { (nic.compute_attributes || {})['identity'].to_s }
      nics = interfaces.select(&:physical?)
      return nics.find { |nic| identity.call(nic).casecmp?(adapter[:id].to_s) } unless adapter[:action] == 'add'

      added = nics.select { |nic| nic.new_record? && identity.call(nic).empty? && !nic.marked_for_destruction? }
      added.find { |nic| mac && FogExtensions::Hyperv::NetworkAdapter.normalize_mac(nic.mac) == mac } ||
        added.find { |nic| nic.mac.blank? } || added.first
    end

    def hyperv_sync_interfaces
      unmapped_ifaces = interfaces.select do |iface|
        iface.physical? && !iface.marked_for_destruction? && (iface.compute_attributes || {})['identity'].blank?
      end
      return true if unmapped_ifaces.empty?

      logger.info "Mapping #{unmapped_ifaces.count} unknown interfaces for #{name}"

      self.vm = compute_object
      fog_nics = vm.interfaces.dup
      interfaces.each do |iface|
        fog_nics.delete_if { |vmiface| vmiface.id == (iface.compute_attributes || {})['identity'] }
      end

      unmapped_ifaces.each do |nic|
        logger.debug "Matching #{nic.inspect} against #{fog_nics}"
        selected_nic = vm.select_nic(fog_nics, nic)
        if selected_nic.nil?
          logger.warn "Orchestration::Compute: Could not match network interface #{nic.inspect}"
          raise ArgumentError, format(_('Could not find virtual machine network interface matching %s'),
                                      [nic.identifier, nic.ip, nic.name, nic.type].find(&:present?))
        end

        logger.debug "Orchestration::Compute: nic #{nic.inspect} assigned to #{selected_nic.inspect}"
        # The form posts an empty MAC field as ''.
        nic.mac = selected_nic.mac if nic.mac.blank?
        # save! — a NIC that cannot save leaves its identity unmapped, and
        # the silent no-op used to let the sync answer "done" on a row that
        # never landed.
        nic.save!
        fog_nics.delete selected_nic
      end
    end

    # Foreman updates the machine only when the submission has compute attributes, under
    # either key spelling. An API request without them can still remove an adapter or
    # change its MAC, and the machine must not keep the old state.
    def hyperv_machine_edit?(attributes)
      return true if attributes.key?('compute_attributes') || attributes.key?(:compute_attributes)
      return false if uuid.blank?

      ifaces = attributes['interfaces_attributes'] || attributes[:interfaces_attributes]
      rows = ifaces.is_a?(Hash) ? ifaces.values : Array(ifaces)
      rows.any? { |row| hyperv_adapter_row?(row) && hyperv_adapter_edit?(row.to_h.transform_keys(&:to_s)) }
    end

    def hyperv_adapter_edit?(row)
      nic = hyperv_stored_nic(row['id'])
      return false unless nic
      # An interface that was never linked has no adapter to remove, so Foreman does it alone.
      return hyperv_stored_identity(nic).present? if hyperv_removal?(row)

      mac = FogExtensions::Hyperv::NetworkAdapter.normalize_mac(row['mac'])
      mac.present? && mac != FogExtensions::Hyperv::NetworkAdapter.normalize_mac(nic.mac)
    end

    # The cast Rails itself uses to decide that a submitted row is a removal.
    def hyperv_removal?(row)
      ActiveModel::Type::Boolean.new.cast(row['_destroy']) == true
    end

    def hyperv_add_attributes(attributes)
      ifaces = attributes['interfaces_attributes'] || attributes[:interfaces_attributes]
      return unless ifaces.respond_to?(:each)

      # The compute side may arrive under either spelling; mutate the
      # submission's own hash so super sees the rows, never a duplicate key.
      compute = attributes['compute_attributes'] || attributes[:compute_attributes]
      if compute.nil?
        # The API's hash stores a copy of what it is given, so read the stored one back.
        attributes['compute_attributes'] = {}
        compute = attributes['compute_attributes']
      end
      compute['interfaces_attributes'] ||= {}

      # The form sends a hash, the API an array. Rows are filtered first and numbered after,
      # because fog numbers without gaps and the rows are matched by that number.
      rows = ifaces.is_a?(Hash) ? ifaces.values : ifaces
      rows = rows.select { |interface| hyperv_adapter_row?(interface) }
      scvmm = compute_resource&.scvmm_management?
      rows.each_with_index do |interface, idx|
        compute['interfaces_attributes'][idx.to_s] = wire_row(interface, scvmm: scvmm)
      end
    end

    def hyperv_stored_nic(id)
      interfaces.find { |nic| nic.id.to_s == id.to_s } if id.present?
    end

    # An entry describes a Hyper-V adapter only when the interface is a
    # physical one: BMC, bond, bridge and virtual (VLAN-alias) rows carry no
    # adapter, and copying them used to grow one on every host edit.
    def hyperv_adapter_row?(entry)
      return false unless entry.is_a?(Hash)

      foreman_id = entry['id'] || entry[:id]
      if foreman_id.present?
        record = hyperv_stored_nic(foreman_id)
        return record ? record.physical? : false
      end

      type = entry['type'] || entry[:type]
      (type.blank? || type == 'Nic::Managed') &&
        !Foreman::Cast.to_bool(entry['virtual'] || entry[:virtual])
    end

    # Only the keys that validate_hash! accepts go to the compute side, so a host field such as
    # type or mtu never refuses the save. The submitted row keeps all keys.
    def wire_row(interface, scvmm: false)
      gate = ForemanHyperv::InputValidation::NIC_KEYS.map(&:to_s) - %w[tag attached_to]
      row = name_stored_adapter(interface.to_h.transform_keys(&:to_s).slice(*gate))
      row['_destroy'] = '1' if hyperv_removal?(row)
      # SCVMM: Foreman's own MAC rides as :registered_mac — the explicit-MAC
      # gate never sees :mac beside a named pool, and the ask vocabulary stays
      # one key. Direct rows keep :mac; their gates carry no such exclusion.
      if scvmm
        registered = row.delete('mac')
        row['registered_mac'] = registered if registered.present? && row['registered_mac'].blank?
        # The web form locks the MAC of a saved interface and does not send it.
        stored = hyperv_stored_nic(row['id'])&.mac
        row['stored_mac'] = stored if stored.present?
        row = drop_stored_logical_switch(row)
      end
      row
    end

    # A resubmitted logical switch that is the stored one is no ask: the
    # stored value is a create-time intent the wire may never have bound (a
    # template's adapter keeps its own binding), so naming it again reads as
    # a rebind and refuses every host edit, disk included. Only a switch
    # different from the stored one reaches the edit seam's refusal.
    def drop_stored_logical_switch(row)
      stored = hyperv_stored_nic(row['id'])&.compute_attributes
      wanted = stored && (stored['logical_switch_id'] || stored[:logical_switch_id])
      return row if wanted.blank?

      nested = row['compute_attributes']
      if nested.is_a?(Hash)
        key = nested.key?('logical_switch_id') ? 'logical_switch_id' : :logical_switch_id
        return row unless nested[key].to_s.casecmp(wanted.to_s).zero?

        row.merge('compute_attributes' => nested.except(key))
      else
        row['logical_switch_id'].to_s.casecmp(wanted.to_s).zero? ? row.except('logical_switch_id') : row
      end
    end

    # An API client may name an interface by its Foreman id alone. Foreman stores
    # the adapter's own id with the interface, and the save path needs that one.
    def name_stored_adapter(row)
      nested = row['compute_attributes']
      compute = nested || row
      nic = hyperv_stored_nic(row['id'])
      return row if nic.nil? || (compute['identity'] || compute[:identity]).present?

      identity = hyperv_stored_identity(nic)
      return row if identity.nil?
      return row.merge('compute_attributes' => nested.to_h.merge('identity' => identity)) if nested

      # In a flat row, name is Foreman's DNS name. It must not rename the adapter.
      row.except('name').merge('identity' => identity)
    end

    def hyperv_stored_identity(nic)
      identity = (nic.compute_attributes || {})['identity'].presence
      return identity if identity

      logger.warn "Interface #{nic.id} of #{name} has no known network adapter, so this request changes none"
      nil
    end
  end
end
