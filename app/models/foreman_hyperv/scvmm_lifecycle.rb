# frozen_string_literal: true

module ForemanHyperv
  # The SCVMM lifecycle: create, save, and destroy through the control plane.
  # The plugin owns the placement scope, the fabric membership gates, the
  # {vm, job, indeterminate} answer map, and the post-create NIC
  # materialization; nothing is torn down blindly. The job wait's polling and
  # its post-job reconciliation ride ScvmmJobWait and ScvmmJobReconciliation,
  # and the disk composition rides ScvmmDisks.
  module ScvmmLifecycle
    extend ActiveSupport::Concern

    # The Secure Boot template value the contract names. The plugin rides the
    # template on Gen 2 machines only, and refuses the ask on Gen 1.
    SCVMM_SECURE_BOOT_TEMPLATE = 'MicrosoftUEFICertificateAuthority'

    SECURE_BOOT_GENERATION_REFUSAL =
      N_('Secure Boot is a Generation 2 machine setting: the machine is a Generation 1 machine, so the ' \
         'secure boot change was refused, not dropped, and nothing was changed.')

    BYTES_PER_MB = 1_048_576

    # The key the frozen SCVMM verb surface cannot carry: naming it is
    # refused, never silently dropped. The wire has NO TPM parameter on ANY
    # New/Set set (measured) — the ask ships refused, and only the true form
    # refuses so core's rollback replay of false succeeds. Dynamic memory,
    # high availability, and preferred owners ride the create/finish/set verbs
    # (the ScvmmVMSettings gates) and are no longer refused here.
    SCVMM_UNSUPPORTED_VM_KEYS = %i[tpm_enabled].freeze
    # The unsupported keys whose ask is a boolean: only a TRUE ask refuses; the false form replays.
    SCVMM_BOOLEAN_UNSUPPORTED_KEYS = %i[tpm_enabled].freeze
    # Keys the create reads ONLY nested (interfaces_attributes rows): a flat
    # top-level row key is refused naming the nesting, never dropped.
    SCVMM_FLAT_NIC_KEYS = %i[
      vm_network_id vm_subnet_id logical_switch_id port_classification_id
      mac_address_type mac_address_pool_id ipv4_address_type ipv4_address_pool_id
      ipv6_address_type ipv6_address_pool_id vlan_enabled vlan_id
    ].freeze

    PLACEMENT_BOTH_REFUSAL =
      N_('Creating through an SCVMM-managed compute resource takes ONE placement scope: a cloud xor a host ' \
         'group. Both were named; nothing was asked of the SCVMM server and nothing was created.')
    PLACEMENT_NONE_REFUSAL =
      N_('Creating through an SCVMM-managed compute resource needs a placement: a cloud, a host group, an ' \
         'explicit host, or a VM template for SCVMM to rate and pick a host from. None was named; nothing ' \
         'was asked of the SCVMM server and nothing was created.')
    HOST_SCOPE_REFUSAL =
      N_('The host %<value>s does not belong to the placement scope named for the create; nothing was ' \
         'asked of the SCVMM server and nothing was created.')
    UNSUPPORTED_KEY_REFUSAL =
      N_('The SCVMM control plane cannot carry %<key>s for a virtual machine on this compute resource; ' \
         'the setting was refused, not dropped, and nothing was changed.')
    FLAT_NIC_KEY_REFUSAL =
      N_('SCVMM network adapter setting %<key>s must be nested under interfaces_attributes, not at the ' \
         'top level of the VM payload; the request was refused so nothing is silently dropped.')
    TRANSPORT_INDETERMINATE_REFUSAL =
      N_('The SCVMM create ended indeterminate: the connection failed mid-create (%<error>s) and the ' \
         'SCVMM server\'s state is unknown. Nothing was torn down — the server\'s state is the ' \
         'operator\'s to check.')

    protected

    # The create: validate the scope and the fabric membership first, compose
    # the compound create's intent, then route the answer — handoff, or
    # indeterminate.
    def scvmm_create_vm(attr)
      # The create-time fabric grace: a gate reference the cached fabric does
      # not name re-reads its group live at most once before the refusal
      # stands (the tracking hash arms the grace for this create).
      @scvmm_fabric_reread = {}
      ForemanHyperv::InputValidation.validate_hash!(attr, context: :vm)
      attr = attr.to_hash.deep_symbolize_keys if attr.respond_to?(:to_hash)
      attr = vm_instance_defaults.merge(attr)
      attr.delete :id
      start = Foreman::Cast.to_bool(attr.delete(:start))
      # A bootdisk machine must not boot during its own build (the contract's
      # power sequencing; core's setComputePowerUp boots it after the attach).
      start = false if attr[:provision_method].to_s == 'bootdisk'
      # A host create names a provision method; a bare resource create does
      # not — the job wait reconciles a host create against the host's
      # committed row, and fails rather than power an orphan.
      host_expected = attr[:provision_method].present? || attr.key?(:provision_method)

      apply_firmware_attributes(attr)
      scvmm_refuse_secure_boot_generation!(attr[:generation].to_i) if attr.key?(:secure_boot_enabled)
      scvmm_refuse_unsupported_vm_keys!(attr)
      scvmm_refuse_flat_nic_keys!(attr)
      # The direct twin's completeness check — an explicit zero refuses here
      # instead of falling to the SCVMM server's own defaults.
      validate_vm(attr)
      scvmm_validate_placement!(attr)
      scvmm_validate_settings!(attr)
      interfaces = scvmm_validate_interfaces(attr)
      volumes = scvmm_validate_volumes(attr)

      answer = scvmm_compound_create(attr, interfaces, volumes)
      scvmm_route_create_answer(answer, start, interfaces, host_expected, attr)
    end

    # The save: named edits ride the frozen verb's parameters; the NIC and
    # disk rows ride their own requests. A key the verb cannot carry is
    # refused naming the key — the direct twin's silent drops are not.
    def scvmm_save_vm(uuid, web_attr)
      ForemanHyperv::InputValidation.validate_id!(uuid)
      attr = web_attr.deep_symbolize_keys
      ForemanHyperv::InputValidation.validate_hash!(attr, context: :vm)
      # The firmware merge rides the edit WITHOUT the generation: a machine's
      # generation is a create-time fact the verb cannot carry.
      attr = apply_firmware_attributes(attr, set_generation: false) if attr[:foreman_firmware].present?
      scvmm_refuse_unsupported_vm_keys!(attr)
      scvmm_refuse_flat_nic_keys!(attr)
      attr.delete :start

      vm = find_vm_by_uuid(uuid)
      changes = scvmm_vm_changes(vm, attr)
      # The edit's own answer merges into the model: the mapped row after the
      # edit rides back, so the trailing reload never pays a second shell.
      # The machine's own SCVMM-id hint rides the verb: the row answers the
      # indexed -ID fast path instead of the full scan.
      reply = nil
      reply = client.set_scvmm_vm(id: scvmm_wire_id(vm), scvmm_id: vm.scvmm_id.presence, **changes) if changes.any?
      scvmm_update_interfaces(vm, attr) if attr.key?(:interfaces_attributes)
      scvmm_update_volumes(vm, attr) if attr.key?(:volumes_attributes)
      if reply
        scvmm_remember_ids([reply])
        vm.merge_attributes(reply)
      end
      vm
    end

    # The destroy: the checkpoint guard is the removal's own atomic step — it
    # refuses BEFORE any mutation when the machine carries checkpoints, so no
    # pre-read pays a shell to answer what the wire already knows — then the
    # removal (which releases the cluster role, the machine's own disks, and
    # the Static MAC/IP pool grants), then the hint, the route and the ride.
    def scvmm_destroy_vm(uuid)
      ForemanHyperv::InputValidation.validate_id!(uuid)
      client.remove_scvmm_vm(id: uuid, scvmm_id: cached_scvmm_id(uuid), force: false, delete_vhd: true)
      forget_scvmm_id(uuid)
      drop_cluster_route(uuid)
      abandon_bootdisk_ride(uuid)
      true
    rescue Fog::Hyperv::Errors::OperationRefused => e
      # The removal's own guard refuses (the machine carries checkpoints):
      # fog's text rides as-is, sanitized — the machine stays untouched.
      raise ForemanHyperv::OperationRefused, sanitize_text(e.message.to_s)
    rescue ActiveRecord::RecordNotFound, Fog::Errors::NotFound
      forget_scvmm_id(uuid)
      drop_cluster_route(uuid)
      abandon_bootdisk_ride(uuid)
      true
    end

    private

    # Scope: cloud xor host group, and a named scope or explicit host always.
    # A named scope must exist in the fabric, and a named host must belong to
    # it (the fabric answers the membership).
    def scvmm_validate_placement!(attr)
      cloud = attr[:cloud_id].presence
      group = attr[:host_group_id].presence
      raise ForemanHyperv::OperationRefused, format(_(PLACEMENT_BOTH_REFUSAL)) if cloud && group

      if cloud.blank? && group.blank?
        # A template (or an image) IS a placement: SCVMM rates and picks a host
        # from it. Nothing at all is the only refusal.
        if attr[:vm_host].blank? && attr[:vm_template_id].blank? && attr[:image_id].blank?
          raise ForemanHyperv::OperationRefused, format(_(PLACEMENT_NONE_REFUSAL))
        end

        scvmm_validate_host_scope!(attr, nil, nil)
      else
        scvmm_validate_host_scope!(attr, scvmm_scope_row(:clouds, cloud), scvmm_scope_row(:host_groups, group))
      end
      scvmm_validate_fabric_memberships!(attr)
    end

    def scvmm_scope_row(section, ref)
      return nil if ref.blank?

      rows = section == :clouds ? scvmm_clouds : scvmm_host_groups
      row = scvmm_find_fabric(rows, section, ref)
      refusal = section == :clouds ? :cloud_missing : :host_group_missing
      raise scvmm_refusal(refusal, value: ref) unless row

      row
    end

    def scvmm_validate_host_scope!(attr, cloud_row, group_row)
      ref = attr[:vm_host].presence
      return unless ref

      host = scvmm_find_fabric(scvmm_hosts, :hosts, ref)
      raise scvmm_refusal(:host_missing, value: ref) unless host
      return if cloud_row.nil? && group_row.nil?

      in_scope = if cloud_row
                   scvmm_ids(cloud_row[:host_group_ids]).include?(host[:host_group_id].to_s.downcase)
                 else
                   host[:host_group_id].to_s.casecmp(group_row[:id].to_s).zero?
                 end
      # The echoed value rides Text.sanitize: the refusal reaches Foreman's
      # sprintf, and a stray % or control character in a value must not join it.
      safe_ref = ForemanHyperv::Text.sanitize(ref)
      raise ForemanHyperv::OperationRefused, format(_(HOST_SCOPE_REFUSAL), value: safe_ref) unless in_scope
    end

    # Template, hardware profile, and storage classification: named means
    # they must exist in the fabric (the gate refuses before any wire).
    def scvmm_validate_fabric_memberships!(attr)
      { vm_template_id: %i[vm_templates template_missing],
        hardware_profile_id: %i[hardware_profiles hardware_profile_missing],
        storage_classification_id: %i[storage_classifications storage_missing] }.each do |key, (section, refusal)|
        ref = attr[key].presence
        next unless ref

        found = scvmm_fabric_section_row(section, ref)
        raise scvmm_refusal(refusal, value: ref) unless found
      end
    end

    def scvmm_fabric_section_row(section, ref)
      rows = case section
             when :vm_templates then scvmm_vm_templates
             when :hardware_profiles then scvmm_hardware_profiles
             else scvmm_storage_classifications
             end
      scvmm_find_fabric(rows, section, ref)
    end

    def scvmm_refuse_unsupported_vm_keys!(attr)
      key = SCVMM_UNSUPPORTED_VM_KEYS.find { |k| scvmm_unsupported_key_asked?(attr, k) }
      return unless key

      raise ForemanHyperv::OperationRefused, format(_(UNSUPPORTED_KEY_REFUSAL), key: key)
    end

    # A boolean ask refuses only when it is TRUE: core's rollback replay carries
    # the setting's false form, and refusing that would make the replay itself
    # fail. A non-blank list still refuses.
    def scvmm_unsupported_key_asked?(attr, key)
      value = attr[key]
      return false if value.nil? || value == ''
      return Foreman::Cast.to_bool(value) if SCVMM_BOOLEAN_UNSUPPORTED_KEYS.include?(key)

      true
    end

    # A dedicated refusal, not UNSUPPORTED_KEY_REFUSAL: SCVMM DOES carry these
    # keys — nested. The form nests (the core wrapper owns the shape); only a
    # hand-built flat payload lands here, and its NIC intent must not drop
    # silently at the nested-reading gate.
    def scvmm_refuse_flat_nic_keys!(attr)
      key = SCVMM_FLAT_NIC_KEYS.find { |k| !attr[k].nil? && attr[k] != '' }
      return unless key

      raise ForemanHyperv::OperationRefused, format(_(FLAT_NIC_KEY_REFUSAL), key: key)
    end

    # ONE shell: the compound create. A sentinel refusal or a miss re-raises
    # as-is (nothing was created); a transport failure that leaves the outcome
    # unknown is indeterminate — the wire ran, the answer did not.
    def scvmm_compound_create(attr, interfaces, volumes)
      client.new_scvmm_vm(**scvmm_create_intent(attr, scvmm_compose_nic_children(interfaces), volumes))
    rescue ArgumentError, Fog::Hyperv::Errors::OperationRefused, Fog::Errors::NotFound
      raise
    rescue StandardError => e
      # Text.sanitize guards the capture: Foreman::Exception#message runs the
      # message through `% @params` — a stray % or control char would crash it.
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
        # A clone's generation comes from its template (the probe's record).
        generation: attr[:vm_template_id].presence ? nil : attr[:generation],
        secure_boot_enabled: scvmm_secure_boot_enabled(attr),
        secure_boot_template: scvmm_secure_boot_template(attr),
        description: attr[:notes].presence,
        memory: scvmm_memory_mb(attr),
        dynamic_memory_enabled: scvmm_tri_state(attr[:dynamic_memory_enabled]),
        memory_minimum: scvmm_bound_mb(attr[:memory_minimum]),
        memory_maximum: scvmm_bound_mb(attr[:memory_maximum]),
        cpu_count: scvmm_cpu_count(attr),
        network_adapters: pairs.map(&:first),
        hard_drives: scvmm_compose_disk_children(volumes, attr),
        avoid_macs: scvmm_foreman_known_macs
      }
    end

    # The Secure Boot template rides Gen 2 only; the strict boolean rides every
    # named ask (a plain false is no longer dropped), and Gen 1 refuses.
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
      mb = attr[:memory_startup].to_i / BYTES_PER_MB
      mb.positive? ? mb : nil
    end

    def scvmm_cpu_count(attr)
      count = attr[:processor_count].to_i
      count.positive? ? count : nil
    end

    # The two-way answer map: handoff, or indeterminate. The create answers
    # immediately — no sync window rides it — so a job means the wait, and no
    # job and no row is the indeterminate refusal.
    def scvmm_route_create_answer(answer, start, interfaces, host_expected, attr)
      row = answer[:vm]
      job = answer[:job]
      return scvmm_indeterminate_create(job) if row.nil?

      server = client.servers.new(row)
      server.scvmm_job_id = job[:id] if job
      # A blank-path create rides SCVMM's own placement pick back onto the
      # model, the way the direct arm writes its own path.
      server.placement_path = answer[:placement_path] if answer[:placement_path].present?
      planned = scvmm_planned_mac_entries(answer[:chosen_macs], scvmm_compose_nic_children(interfaces))
      server.scvmm_planned_macs = planned if planned.any?
      if job
        # The grants and NIC map ride the job wait — no adapters until it completes.
        scvmm_schedule_job_wait(row, job, start, interfaces, host_expected, attr)
      else
        # No job captured: nothing to poll and nothing to defer to.
        logger.warn "Hyperv #{name}: the SCVMM create answered no job; the machine stays untracked"
      end
      server
    end

    # Every MAC Foreman already knows — the picker's taken set starts there,
    # so a create never answers an address another machine holds. The
    # normalization drops the malformed and the all-zero; fog re-normalizes
    # every entry into its bare-hex taken set.
    def scvmm_foreman_known_macs
      Nic::Base.where.not(mac: [nil, '']).pluck(:mac).filter_map do |mac|
        FogExtensions::Hyperv::NetworkAdapter.normalize_mac(mac)
      end
    end

    # The create's own MAC answers, each pinned to the position of the wire
    # row that composed its child: the answer's index counts children, and
    # the host-side write-back lands the MACs on Foreman's NICs before the
    # job — and any power-on — runs.
    def scvmm_planned_mac_entries(chosen, pairs)
      Array(chosen).filter_map do |entry|
        position = pairs[entry[:index].to_i]&.last
        next unless position

        { index: entry[:index], mac_address: entry[:mac_address],
          mac_address_pool_id: entry[:mac_address_pool_id], nic_position: position }
      end
    end

    # The frozen verb carries only the named changes; every unnamed parameter
    # is an absent one, never a nil write. A named change equal to the
    # machine's current value is absent too — the write it would compose is a
    # no-op the wire pays for anyway.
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

    # Foreman's notes ARE the wire's Description — one vocabulary in both
    # directions, and a blank clears (fog accepts the empty string).
    def scvmm_description_change(changes, vm, attr)
      description = attr.key?(:description) ? attr[:description] : attr[:notes]
      return if description.nil? || description.to_s == vm.notes.to_s

      changes[:description] = description.to_s
    end

    def scvmm_memory_change(changes, vm, attr)
      return unless attr.key?(:memory_startup)

      mb = attr[:memory_startup].to_i / BYTES_PER_MB
      changes[:memory] = mb if mb != vm.memory_startup.to_i / BYTES_PER_MB
    end

    def scvmm_cpu_change(changes, vm, attr)
      return unless attr.key?(:processor_count)

      count = attr[:processor_count].to_i
      changes[:cpu_count] = count if count != vm.processor_count.to_i
    end

    # The secure-boot boolean rides whenever named (the SCVMM row carries
    # no current state to diff), the template rides only with the true form,
    # and a Generation 1 machine refuses the ask.
    def scvmm_secure_boot_changes(changes, vm, attr)
      return unless attr.key?(:secure_boot_enabled)

      scvmm_refuse_secure_boot_generation!(vm.generation == :BIOS ? 1 : 2)
      enabled = Foreman::Cast.to_bool(attr[:secure_boot_enabled])
      changes[:secure_boot_enabled] = enabled
      changes[:secure_boot_template] = SCVMM_SECURE_BOOT_TEMPLATE if enabled
    end

    # An explicit zero refuses pre-wire — the direct twin's own gate;
    # the create rides validate_vm's, the edit rides this one.
    def scvmm_refuse_nonpositive_sizes!(attr)
      if attr.key?(:memory_startup) && !attr[:memory_startup].to_i.positive?
        raise Foreman::Exception, _('VM lacks memory')
      end
      return unless attr.key?(:processor_count) && !attr[:processor_count].to_i.positive?

      raise Foreman::Exception, _('VM lacks CPUs')
    end

    # The D3 wire identity: the VMId when the machine carries one, the SCVMM
    # ID for a machine the library still holds. Every fog request resolves
    # either.
    def scvmm_wire_id(vm)
      vm.id.presence || vm.scvmm_id
    end
  end
end
