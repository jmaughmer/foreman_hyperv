# frozen_string_literal: true

module ForemanHyperv
  # The SCVMM lifecycle: create, save, and destroy through the control plane.
  # The plugin owns the placement scope, the fabric membership gates, the
  # three-way {vm, job, completed} answer map, and the post-create NIC
  # materialization; nothing is torn down blindly.
  module ScvmmLifecycle
    extend ActiveSupport::Concern

    # The wait owns the whole wait — fog's create answers immediately (an
    # in-window job-status read kills the process, measured). Measured enum
    # (TaskUIState): the wait ends on Completed, SucceedWithInfo, Failed, or
    # Canceled — the wire spells it with ONE l, and a create can end SucceedWithInfo.
    SCVMM_JOB_TERMINAL = /Completed|SucceedWithInfo|Failed|Canceled/i
    SCVMM_JOB_SUCCESS = /Completed|SucceedWithInfo/i
    SCVMM_JOB_POLL_INTERVAL = 5
    SCVMM_JOB_WAIT_CEILING = 30 * 60

    SCVMM_HOST_COMMIT_ATTEMPTS = 5
    SCVMM_HOST_COMMIT_INTERVAL = 1

    # The Secure Boot template value the contract names (the Gen-1 guard stays
    # fog's; the plugin only rides the template on a Gen 2 machine).
    SCVMM_SECURE_BOOT_TEMPLATE = 'MicrosoftUEFICertificateAuthority'

    BYTES_PER_MB = 1_048_576

    # Keys the frozen SCVMM verb surface cannot carry: naming one is refused,
    # never silently dropped — a dropped dynamic-memory or TPM ask is drift.
    SCVMM_UNSUPPORTED_VM_KEYS = %i[dynamic_memory_enabled tpm_enabled preferred_owners].freeze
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
      N_('Creating through an SCVMM-managed compute resource needs a placement: a cloud, a host group, or ' \
         'an explicit host. None was named; nothing was asked of the SCVMM server and nothing was created.')
    HOST_SCOPE_REFUSAL =
      N_('The host %<value>s does not belong to the placement scope named for the create; nothing was ' \
         'asked of the SCVMM server and nothing was created.')
    VOLUME_REFUSAL =
      N_('An SCVMM disk for the create must name the bus, the lun, and the path (missing: %<keys>s); ' \
         'nothing was asked of the SCVMM server and nothing was created.')
    UNSUPPORTED_KEY_REFUSAL =
      N_('The SCVMM control plane cannot carry %<key>s for a virtual machine on this compute resource; ' \
         'the setting was refused, not dropped, and nothing was changed.')
    FLAT_NIC_KEY_REFUSAL =
      N_('SCVMM network adapter setting %<key>s must be nested under interfaces_attributes, not at the ' \
         'top level of the VM payload; the request was refused so nothing is silently dropped.')
    INDETERMINATE_REFUSAL =
      N_('The SCVMM create ended indeterminate: the job %<job>s outlived the sync window and no virtual ' \
         'machine has materialized. Nothing was torn down — the job\'s outcome is the operator\'s to check.')
    INDETERMINATE_NO_JOB_REFUSAL =
      N_('The SCVMM create ended indeterminate: the sync window closed with neither a virtual machine nor ' \
         'a job to track. Nothing was torn down — the SCVMM server\'s state is the operator\'s to check.')
    TRANSPORT_INDETERMINATE_REFUSAL =
      N_('The SCVMM create ended indeterminate: the connection failed mid-create (%<error>s) and the ' \
         'SCVMM server\'s state is unknown. Nothing was torn down — the server\'s state is the ' \
         'operator\'s to check.')
    JOB_FAILED_REFUSAL =
      N_('The SCVMM job ended %<status>s; the machine was not powered on and nothing was torn down — the ' \
         'job\'s outcome is the operator\'s to check.')

    # The job wait's finisher (the Dynflow action calls it across objects, so
    # it is public): completion reconciles the uuid, runs the deferred grants,
    # maps the NICs, and powers on; failure fails loudly, ceiling indeterminate.
    def scvmm_finish_job_wait(scvmm_id, job_id, start_after:, interfaces: [])
      status = scvmm_poll_job(job_id)
      return :indeterminate if status.nil?
      raise Foreman::Exception, format(_(JOB_FAILED_REFUSAL), status: status) unless status.match?(SCVMM_JOB_SUCCESS)

      row = client.get_scvmm_vm(id: scvmm_id)
      host = scvmm_reconcile_host_uuid(row)
      server = client.servers.new(row)
      scvmm_materialize_created_nics(server, Array(interfaces).map(&:deep_symbolize_keys))
      scvmm_reconcile_host_nics(host, server)
      client.start_scvmm_vm(id: row[:id].presence || scvmm_id) if start_after
      :completed
    end

    protected

    # The create: validate the scope and the fabric membership first, compose
    # the compound create's intent, then route the answer — ready, handoff, or
    # indeterminate.
    def scvmm_create_vm(attr)
      ForemanHyperv::InputValidation.validate_hash!(attr, context: :vm)
      attr = attr.to_hash.deep_symbolize_keys if attr.respond_to?(:to_hash)
      attr = vm_instance_defaults.merge(attr)
      attr.delete :id
      start = Foreman::Cast.to_bool(attr.delete(:start))
      # A bootdisk machine must not boot during its own build (the contract's
      # power sequencing; core's setComputePowerUp boots it after the attach).
      start = false if attr[:provision_method].to_s == 'bootdisk'

      apply_firmware_attributes(attr)
      scvmm_refuse_unsupported_vm_keys!(attr)
      scvmm_refuse_flat_nic_keys!(attr)
      # The direct twin's completeness check — an explicit zero refuses here
      # instead of falling to the SCVMM server's own defaults.
      validate_vm(attr)
      scvmm_validate_placement!(attr)
      interfaces = scvmm_validate_interfaces(attr)
      volumes = scvmm_validate_volumes(attr)

      answer = scvmm_compound_create(attr, interfaces, volumes)
      scvmm_route_create_answer(answer, start, interfaces)
    end

    # The save: named edits ride the frozen verb's parameters; the NIC and
    # disk rows ride their own requests. A key the verb cannot carry is
    # refused naming the key — the direct twin's silent drops are not.
    def scvmm_save_vm(uuid, web_attr)
      ForemanHyperv::InputValidation.validate_id!(uuid)
      attr = web_attr.deep_symbolize_keys
      ForemanHyperv::InputValidation.validate_hash!(attr, context: :vm)
      scvmm_refuse_unsupported_vm_keys!(attr)
      attr.delete :start

      vm = find_vm_by_uuid(uuid)
      changes = scvmm_vm_changes(attr)
      client.set_scvmm_vm(id: scvmm_wire_id(vm), **changes) if changes.any?
      scvmm_update_interfaces(vm, attr) if attr.key?(:interfaces_attributes)
      scvmm_update_volumes(vm, attr) if attr.key?(:volumes_attributes)
      vm.reload
    end

    # The destroy: the checkpoint guard runs on the raw D3 row BEFORE any
    # mutation — a chain that cannot be seen cannot be proven absent — then
    # the removal (which releases the cluster role, the machine's own disks,
    # and the Static MAC/IP pool grants), then the route and the ride.
    def scvmm_destroy_vm(uuid)
      ForemanHyperv::InputValidation.validate_id!(uuid)
      row = client.get_scvmm_vm(id: uuid)
      case row[:has_checkpoints]
      when true then raise ForemanHyperv::OperationRefused, Hyperv::DESTROY_CHECKPOINTED_REFUSAL
      when false then nil
      else raise ForemanHyperv::OperationRefused, Hyperv::DESTROY_CHECKPOINT_UNKNOWN_REFUSAL
      end
      client.remove_scvmm_vm(id: uuid, force: false, delete_vhd: true)
      drop_cluster_route(uuid)
      abandon_bootdisk_ride(uuid)
      true
    rescue ActiveRecord::RecordNotFound, Fog::Errors::NotFound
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
        raise ForemanHyperv::OperationRefused, format(_(PLACEMENT_NONE_REFUSAL)) if attr[:vm_host].blank?

        scvmm_validate_host_scope!(attr, nil, nil)
      else
        scvmm_validate_host_scope!(attr, scvmm_scope_row(:clouds, cloud), scvmm_scope_row(:host_groups, group))
      end
      scvmm_validate_fabric_memberships!(attr)
    end

    def scvmm_scope_row(section, ref)
      return nil if ref.blank?

      rows = section == :clouds ? scvmm_clouds : scvmm_host_groups
      row = scvmm_find(rows, ref)
      refusal = section == :clouds ? :cloud_missing : :host_group_missing
      raise scvmm_refusal(refusal, value: ref) unless row

      row
    end

    def scvmm_validate_host_scope!(attr, cloud_row, group_row)
      ref = attr[:vm_host].presence
      return unless ref

      host = scvmm_find(scvmm_hosts, ref)
      raise scvmm_refusal(:host_missing, value: ref) unless host
      return if cloud_row.nil? && group_row.nil?

      in_scope = if cloud_row
                   scvmm_ids(cloud_row[:host_group_ids]).include?(host[:host_group_id].to_s.downcase)
                 else
                   host[:host_group_id].to_s.casecmp(group_row[:id].to_s).zero?
                 end
      raise ForemanHyperv::OperationRefused, format(_(HOST_SCOPE_REFUSAL), value: ref) unless in_scope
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
      scvmm_find(rows, ref)
    end

    # The create's disk children: a row must name the bus, lun, and path the
    # wire demands — a half-composed disk is refused, not invented.
    def scvmm_validate_volumes(attr)
      volumes = nested_attributes_for :volumes, attr[:volumes_attributes]
      volumes.reject! { |volume| volume[:_destroy] == '1' || volume[:_delete] == '1' }
      volumes.each do |volume|
        missing = %i[bus lun path].reject { |key| volume[key].present? }
        next if missing.empty?

        raise ForemanHyperv::OperationRefused, format(_(VOLUME_REFUSAL), keys: missing.join(', '))
      end
      volumes
    end

    def scvmm_refuse_unsupported_vm_keys!(attr)
      key = SCVMM_UNSUPPORTED_VM_KEYS.find { |k| !attr[k].nil? && attr[k] != '' }
      return unless key

      raise ForemanHyperv::OperationRefused, format(_(UNSUPPORTED_KEY_REFUSAL), key: key)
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
      client.new_scvmm_vm(**scvmm_create_intent(attr, interfaces, volumes))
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

    def scvmm_create_intent(attr, interfaces, volumes)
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
        secure_boot_template: scvmm_secure_boot_template(attr),
        description: attr[:notes].presence,
        memory: scvmm_memory_mb(attr),
        cpu_count: scvmm_cpu_count(attr),
        network_adapters: scvmm_compose_nic_children(interfaces),
        hard_drives: scvmm_compose_disk_children(volumes),
        job_timeout: hyperv_scvmm_job_timeout || ScvmmSettings::SCVMM_JOB_TIMEOUT_DEFAULT
      }
    end

    # The Secure Boot template rides Gen 2 only (the Gen-1 guard stays fog's).
    def scvmm_secure_boot_template(attr)
      return unless Foreman::Cast.to_bool(attr[:secure_boot_enabled])
      return unless attr[:generation].to_i == 2

      SCVMM_SECURE_BOOT_TEMPLATE
    end

    def scvmm_memory_mb(attr)
      mb = attr[:memory_startup].to_i / BYTES_PER_MB
      mb.positive? ? mb : nil
    end

    def scvmm_cpu_count(attr)
      count = attr[:processor_count].to_i
      count.positive? ? count : nil
    end

    def scvmm_compose_disk_children(volumes)
      volumes.map do |volume|
        { path: volume[:path].presence, size: volume[:size].presence }.compact
      end
    end

    # The three-way answer map: ready, handoff, or indeterminate.
    def scvmm_route_create_answer(answer, start, interfaces)
      row = answer[:vm]
      job = answer[:job]
      if answer[:completed]
        server = client.servers.new(row)
        scvmm_materialize_created_nics(server, interfaces)
        server.start if start
        return server
      end
      return scvmm_indeterminate_create(job) if row.nil?

      server = client.servers.new(row)
      server.scvmm_job_id = job[:id] if job
      server.scvmm_status = job[:status] if job
      if job
        # The grants and NIC map ride the job wait — no adapters until it completes.
        ForemanTasks.async_task(ForemanHyperv::ScvmmJobWait, id, row[:scvmm_id], job[:id], start, interfaces)
      else
        # No job captured: nothing to poll and nothing to defer to.
        logger.warn "Hyperv #{name}: the SCVMM create answered no job; the machine stays untracked"
      end
      server
    end

    def scvmm_indeterminate_create(job)
      message = job ? format(_(INDETERMINATE_REFUSAL), job: job[:id]) : format(_(INDETERMINATE_NO_JOB_REFUSAL))
      raise StrandIndeterminate, message
    end

    # The frozen verb carries only the named changes; every unnamed parameter
    # is an absent one, never a nil write.
    def scvmm_vm_changes(attr)
      changes = {}
      changes[:name] = attr[:name] if attr.key?(:name) && attr[:name].present?
      changes[:description] = attr[:description] if attr.key?(:description) && attr[:description].present?
      changes[:notes] = attr[:notes].presence if attr.key?(:notes)
      changes[:memory] = scvmm_memory_mb(attr) if attr.key?(:memory_startup) && scvmm_memory_mb(attr)
      changes[:cpu_count] = scvmm_cpu_count(attr) if attr.key?(:processor_count) && scvmm_cpu_count(attr)
      changes[:secure_boot_template] = SCVMM_SECURE_BOOT_TEMPLATE if Foreman::Cast.to_bool(attr[:secure_boot_enabled])
      changes
    end

    # The save-path disk edit: removals take the drive by its SCVMM identity;
    # new rows carry the bus/lun/path the wire demands. A resize is not on the
    # frozen Phase 4 surface (the expand rides Phase 5) and stays a no-op.
    def scvmm_update_volumes(vm, attr)
      volumes = nested_attributes_for :volumes, attr[:volumes_attributes]
      volumes.each do |volume|
        identity = volume[:identity].presence || volume[:id]
        if volume[:_destroy] == '1' || volume[:_delete] == '1'
          client.remove_scvmm_vm_hard_disk_drive(id: scvmm_wire_id(vm), hard_disk_drive_id: identity) if identity
          next
        end
        next if identity.present?

        missing = %i[bus lun path].reject { |key| volume[key].present? }
        raise ForemanHyperv::OperationRefused, format(_(VOLUME_REFUSAL), keys: missing.join(', ')) unless missing.empty?

        client.add_scvmm_vm_hard_disk_drive(id: scvmm_wire_id(vm), bus: volume[:bus], lun: volume[:lun],
                                            path: volume[:path], size: volume[:size],
                                            controller_type: volume[:controller_type], name: volume[:name])
      end
    end

    # The job wait's poll: the terminal vocabulary the create poll rides; a
    # failed read keeps polling (one unreachable read is not a failed job)
    # until the ceiling answers indeterminate.
    def scvmm_poll_job(job_id)
      deadline = Time.now.utc + SCVMM_JOB_WAIT_CEILING
      loop do
        status = scvmm_job_status(job_id)
        return status if status.match?(SCVMM_JOB_TERMINAL)
        break if Time.now.utc >= deadline

        sleep SCVMM_JOB_POLL_INTERVAL
      end
      nil
    end

    def scvmm_job_status(job_id)
      client.get_scvmm_job(id: job_id)[:status].to_s
    rescue StandardError => e
      logger.warn "Hyperv #{name}: the SCVMM job read failed (#{e.class}); the wait keeps polling"
      ''
    end

    # The finding-5 safety net: the host's uuid is corrected when the
    # reconciled row disagrees with it. The machine was created through
    # SCVMM; its VMId is the identity every later read rides.
    # It answers the resolved host for the job wait's NIC map.
    def scvmm_reconcile_host_uuid(row)
      vmid = row[:id].presence
      return nil unless vmid

      host = scvmm_find_committed_host(vmid, row[:scvmm_id].to_s)
      if host.nil?
        logger.warn "Hyperv #{name}: no committed host matched #{vmid} after SCVMM job wait; " \
                    'UUID/NIC reconciliation skipped'
        return nil
      end
      return host if host.uuid.to_s.casecmp(vmid.to_s).zero?

      # Surgical: the uuid joins the materialized identity, validations have no say.
      host.update_column(:uuid, vmid) # rubocop:disable Rails/SkipsModelValidations -- the identity correction
      logger.info "Hyperv #{name}: reconciled a machine's uuid to its materialized VMId after the job wait"
      host
    end

    # Bounded retry: the host row can commit after a fast job's completion read.
    def scvmm_find_committed_host(vmid, scvmm_id)
      SCVMM_HOST_COMMIT_ATTEMPTS.times do |attempt|
        host = Host::Managed.where(compute_resource_id: id, uuid: [vmid, scvmm_id]).first
        return host if host
        break if attempt + 1 >= SCVMM_HOST_COMMIT_ATTEMPTS

        sleep SCVMM_HOST_COMMIT_INTERVAL
      end
      nil
    end

    # The D3 wire identity: the VMId when the machine carries one, the SCVMM
    # ID for a machine the library still holds. Every fog request resolves
    # either.
    def scvmm_wire_id(vm)
      vm.id.presence || vm.scvmm_id
    end
  end
end
