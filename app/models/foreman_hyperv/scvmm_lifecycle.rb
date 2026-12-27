# frozen_string_literal: true

module ForemanHyperv
  # Create, change and destroy in SCVMM mode; the job wait and disks live in their own concerns.
  module ScvmmLifecycle
    extend ActiveSupport::Concern

    SCVMM_SECURE_BOOT_TEMPLATE = 'MicrosoftUEFICertificateAuthority'

    SECURE_BOOT_GENERATION_REFUSAL =
      N_('Secure Boot is a Generation 2 machine setting: the machine is a Generation 1 machine, so the ' \
         'secure boot change was refused, not dropped, and nothing was changed.')

    # A flat NIC row is refused rather than silently dropped.
    SCVMM_FLAT_NIC_KEYS = %i[
      vm_network_id vm_subnet_id logical_switch_id port_classification_id
      mac_address_type mac_address_pool_id ipv4_address_type ipv4_address_pool_id
      ipv6_address_type ipv6_address_pool_id vlan_enabled vlan_id
    ].freeze

    FLAT_NIC_KEY_REFUSAL =
      N_('SCVMM network adapter setting %{key} must be nested under interfaces_attributes, not at the ' \
         'top level of the VM payload; the request was refused so nothing is silently dropped.')
    TRANSPORT_INDETERMINATE_REFUSAL =
      N_('The SCVMM create ended indeterminate: the connection failed mid-create (%{error}) and the ' \
         'SCVMM server\'s state is unknown. Nothing was torn down — the server\'s state is the ' \
         'operator\'s to check.')

    protected

    def scvmm_create_vm(attr)
      @scvmm_fabric_reread = {}
      ForemanHyperv::InputValidation.validate_hash!(attr, context: :vm)
      attr = attr.to_hash.deep_symbolize_keys if attr.respond_to?(:to_hash)
      attr = vm_instance_defaults.merge(attr)
      attr.delete :id
      attr[:name] = vm_name_for_create(attr[:name])
      start = Foreman::Cast.to_bool(attr.delete(:start))
      start = false if attr[:provision_method].to_s == 'bootdisk'
      host_expected = attr[:provision_method].present? || attr.key?(:provision_method)

      apply_firmware_attributes(attr)
      scvmm_refuse_secure_boot_generation!(attr[:generation].to_i) if attr.key?(:secure_boot_enabled)
      scvmm_validate_create_tpm!(attr)
      scvmm_refuse_flat_nic_keys!(attr)
      validate_vm(attr)
      scvmm_validate_placement!(attr)
      scvmm_validate_settings!(attr)
      interfaces = scvmm_validate_interfaces(attr)
      interfaces = scvmm_apply_default_mac_pools(interfaces, attr)
      volumes = scvmm_validate_volumes(attr)

      answer = scvmm_compound_create(attr, interfaces, volumes)
      scvmm_route_create_answer(answer, start, interfaces, host_expected, attr)
    end

    # Unnamed verb parameters stay absent; an unsupported key refuses the edit.
    def scvmm_save_vm(uuid, web_attr)
      ForemanHyperv::InputValidation.validate_id!(uuid)
      attr = web_attr.deep_symbolize_keys
      ForemanHyperv::InputValidation.validate_hash!(attr, context: :vm)
      secure_boot_chosen = attr[:foreman_firmware].to_s == 'uefi_secure_boot'
      attr = apply_firmware_attributes(attr, set_generation: false) if secure_boot_chosen
      scvmm_refuse_flat_nic_keys!(attr)
      attr.delete :start

      vm = find_vm_by_uuid(uuid)
      changes = scvmm_vm_changes(vm, attr)
      devices = scvmm_device_edit_rows(vm, attr)
      reply = nil
      reply = client.set_scvmm_vm(**scvmm_vm_ref(vm), **changes) if changes.any?
      scvmm_apply_device_edits(vm, devices)
      if reply
        scvmm_remember_ids([reply])
        vm.merge_attributes(reply)
      end
      vm
    end

    def scvmm_destroy_vm(uuid)
      ForemanHyperv::InputValidation.validate_id!(uuid)
      client.remove_scvmm_vm(id: uuid, scvmm_id: cached_scvmm_id(uuid), force: false, delete_vhd: true)
      forget_scvmm_id(uuid)
      drop_cluster_route(uuid)
      abandon_bootdisk_ride(uuid)
      true
    rescue Fog::Hyperv::Errors::OperationRefused => e
      raise ForemanHyperv::OperationRefused, sanitize_text(e.message.to_s)
    rescue ActiveRecord::RecordNotFound, Fog::Errors::NotFound
      forget_scvmm_id(uuid)
      drop_cluster_route(uuid)
      abandon_bootdisk_ride(uuid)
      true
    end

    private

    def scvmm_refuse_flat_nic_keys!(attr)
      key = SCVMM_FLAT_NIC_KEYS.find { |k| !attr[k].nil? && attr[k] != '' }
      return unless key

      raise ForemanHyperv::OperationRefused, format(_(FLAT_NIC_KEY_REFUSAL), key: key)
    end

    def scvmm_validate_create_tpm!(attr)
      return unless scvmm_tpm_requested?(attr)

      if attr[:vm_template_id].present?
        template = scvmm_find(scvmm_vm_templates, attr[:vm_template_id])
        scvmm_refuse_tpm_generation!(template[:generation]) if template && template[:generation].present?
      else
        scvmm_refuse_tpm_generation!(attr[:generation])
      end
    end

    # Once the wire runs, a transport failure is indeterminate rather than a refusal.
    def scvmm_compound_create(attr, interfaces, volumes)
      client.new_scvmm_vm(**scvmm_create_intent(attr, scvmm_compose_nic_children(interfaces), volumes))
    rescue ArgumentError, Fog::Hyperv::Errors::OperationRefused, Fog::Errors::NotFound
      raise
    rescue StandardError => e
      safe_msg = ForemanHyperv::Text.sanitize(e.message)
      Rails.logger.warn("SCVMM compound create failed: #{e.class}: #{safe_msg}")
      Rails.logger.warn(e.backtrace&.first(20)&.join("\n").to_s)
      raise StrandIndeterminate, format(_(TRANSPORT_INDETERMINATE_REFUSAL), error: "#{e.class}: #{safe_msg}")
    end

    def scvmm_create_intent(attr, pairs, volumes)
      {
        name: attr[:name],
        vm_host: attr[:vm_host].presence,
        path: attr[:placement_path].presence,
        cloud: attr[:cloud_id].presence,
        host_group: attr[:host_group_id].presence,
        vm_template: attr[:vm_template_id].presence,
        hardware_profile: attr[:hardware_profile_id].presence,
        generation: attr[:vm_template_id].presence ? nil : attr[:generation],
        secure_boot_enabled: scvmm_secure_boot_enabled(attr),
        secure_boot_template: scvmm_secure_boot_template(attr),
        tpm_enabled: scvmm_tpm_create_value(attr),
        description: attr[:notes].presence,
        memory: scvmm_memory_mb(attr),
        dynamic_memory_enabled: scvmm_tri_state(attr[:dynamic_memory_enabled]),
        memory_minimum: scvmm_bound_mb(attr[:memory_minimum]),
        memory_maximum: scvmm_bound_mb(attr[:memory_maximum]),
        cpu_count: scvmm_cpu_count(attr),
        network_adapters: pairs.map(&:first),
        hard_drives: scvmm_compose_disk_children(volumes, attr),
        avoid_macs: scvmm_foreman_known_macs(pairs.map(&:first))
      }
    end

    def scvmm_secure_boot_template(attr)
      return unless Foreman::Cast.to_bool(attr[:secure_boot_enabled])
      return unless attr[:generation].to_i == 2

      SCVMM_SECURE_BOOT_TEMPLATE
    end

    def scvmm_secure_boot_enabled(attr)
      return nil unless attr.key?(:secure_boot_enabled)

      Foreman::Cast.to_bool(attr[:secure_boot_enabled])
    end

    def scvmm_refuse_secure_boot_generation!(generation)
      return unless generation == 1

      raise ForemanHyperv::OperationRefused, _(SECURE_BOOT_GENERATION_REFUSAL)
    end

    def scvmm_memory_mb(attr)
      mb = scvmm_mb(attr[:memory_startup])
      mb.positive? ? mb : nil
    end

    def scvmm_cpu_count(attr)
      count = attr[:processor_count].to_i
      count.positive? ? count : nil
    end

    def scvmm_route_create_answer(answer, start, interfaces, host_expected, attr)
      row = answer[:vm]
      job = answer[:job]
      return scvmm_indeterminate_create(job) if row.nil?

      server = client.servers.new(row)
      server.scvmm_job_id = job[:id] if job
      server.placement_path = answer[:placement_path] if answer[:placement_path].present?
      planned = scvmm_planned_mac_entries(answer[:chosen_macs], scvmm_compose_nic_children(interfaces))
      server.scvmm_planned_macs = planned if planned.any?
      if job
        scvmm_schedule_job_wait(row, job, start, interfaces, host_expected, attr)
      else
        logger.warn "Hyperv #{name}: the SCVMM create answered no job; the machine stays untracked"
      end
      server
    end

    def scvmm_foreman_known_macs(rows)
      refs = rows.filter_map { |row| row[:mac_address_pool] }.uniq
      return [] if refs.empty?

      macs = Nic::Base.where.not(mac: [nil, '']).pluck(:mac).uniq.filter_map do |mac|
        FogExtensions::Hyperv::NetworkAdapter.normalize_mac(mac)
      end
      ranges = refs.map { |ref| scvmm_mac_pool_range(ref) }
      return macs if ranges.any?(&:nil?)

      macs.select { |mac| ranges.any? { |range| range.cover?(mac.delete(':').hex) } }
    end

    def scvmm_mac_pool_range(ref)
      pool = scvmm_find_fabric(scvmm_mac_pools, :mac_pools, ref) || {}
      first, last = pool.values_at(:mac_address_range_start, :mac_address_range_end).map { |mac| mac.to_s.delete(':-') }
      first.hex..last.hex unless first.empty? || last.empty?
    end

    def scvmm_planned_mac_entries(chosen, pairs)
      Array(chosen).filter_map do |entry|
        position = pairs[entry[:index].to_i]&.last
        next unless position

        { index: entry[:index], mac_address: entry[:mac_address],
          mac_address_pool_id: entry[:mac_address_pool_id], nic_position: position }
      end
    end

    def scvmm_vm_changes(vm, attr)
      scvmm_refuse_nonpositive_sizes!(attr)
      changes = {}
      changes[:name] = attr[:name] if attr.key?(:name) && attr[:name].present? && attr[:name] != vm.name
      scvmm_description_change(changes, vm, attr)
      scvmm_memory_change(changes, vm, attr)
      scvmm_cpu_change(changes, vm, attr)
      scvmm_secure_boot_changes(changes, vm, attr)
      scvmm_settings_changes(changes, vm, attr)
      changes
    end

    def scvmm_description_change(changes, vm, attr)
      description = attr.key?(:description) ? attr[:description] : attr[:notes]
      return if description.nil? || description.to_s == vm.notes.to_s

      changes[:description] = description.to_s
    end

    def scvmm_memory_change(changes, vm, attr)
      return unless attr.key?(:memory_startup)

      mb = scvmm_mb(attr[:memory_startup])
      changes[:memory] = mb if mb != scvmm_mb(vm.memory_startup)
    end

    def scvmm_cpu_change(changes, vm, attr)
      return unless attr.key?(:processor_count)

      count = attr[:processor_count].to_i
      changes[:cpu_count] = count if count != vm.processor_count.to_i
    end

    def scvmm_secure_boot_changes(changes, vm, attr)
      return unless attr.key?(:secure_boot_enabled)

      scvmm_refuse_secure_boot_generation!(vm.generation == :BIOS ? 1 : 2)
      enabled = Foreman::Cast.to_bool(attr[:secure_boot_enabled])
      changes[:secure_boot_enabled] = enabled
      changes[:secure_boot_template] = SCVMM_SECURE_BOOT_TEMPLATE if enabled
    end

    def scvmm_refuse_nonpositive_sizes!(attr)
      if attr.key?(:memory_startup) && !attr[:memory_startup].to_i.positive?
        raise Foreman::Exception, _('VM lacks memory')
      end
      return unless attr.key?(:processor_count) && !attr[:processor_count].to_i.positive?

      raise Foreman::Exception, _('VM lacks CPUs')
    end

    def scvmm_wire_id(vm)
      vm.id.presence || vm.scvmm_id
    end
  end
end
