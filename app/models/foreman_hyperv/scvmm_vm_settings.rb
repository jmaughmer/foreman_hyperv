# frozen_string_literal: true

module ForemanHyperv
  # Dynamic memory, high availability and preferred owners in SCVMM mode. Checked against the
  # cached fabric at create. On an edit they are refused while the machine runs, because SCVMM
  # changes them only when it is off.
  module ScvmmVMSettings
    # The settings that SCVMM changes only while the machine is off.
    SCVMM_VM_OFF_KEYS = %i[
      dynamic_memory_enabled memory_minimum memory_maximum highly_available preferred_owners tpm_enabled
    ].freeze

    HA_CLUSTER_REFUSAL =
      N_('A highly-available machine needs a failover cluster: %{value} places the machine on no ' \
         'host the fabric names in any cluster. Nothing was asked of the SCVMM server and nothing ' \
         'was changed.')
    HA_CSV_REFUSAL =
      N_('A highly-available machine needs shared cluster storage for its configuration: the named ' \
         'placement path %{value} is not on a cluster shared volume the fabric names. Nothing was ' \
         'asked of the SCVMM server and nothing was changed.')
    OWNERS_CLUSTER_REFUSAL =
      N_('Preferred owners must be hosts of the cluster the machine belongs to: %{value} name no ' \
         'host the fabric places in it. Nothing was asked of the SCVMM server and nothing was ' \
         'changed.')
    OWNERS_DUPLICATE_REFUSAL =
      N_('Preferred owners name the same host more than once (%{value}) — the cluster keeps one ' \
         'entry per host, so list each owner once. Nothing was asked of the SCVMM server and ' \
         'nothing was changed.')
    OWNERS_CLEAR_REFUSAL =
      N_('The preferred owner list cannot be cleared from Foreman. Clear it in the VMM console. ' \
         'Nothing was changed.')
    VM_OFF_RUNNING_REFUSAL =
      N_('The settings %{keys} apply only while the machine is off; it is running, and the edit is ' \
         'refused rather than auto-stopping it. Stop the machine, then edit it.')
    TPM_GENERATION_REFUSAL =
      N_('TPM requires Generation 2 (UEFI); the requested change was refused and nothing was changed.')
    TPM_HOST_REFUSAL =
      N_('Virtual TPM is not supported on %{value} (%{reason}). Nothing was asked of the SCVMM server ' \
         'and nothing was changed.')
    TPM_SCOPE_REFUSAL =
      N_('No host in %{value} supports virtual TPM (requires Hyper-V 10.0+ with passing attestation). ' \
         'Nothing was asked of the SCVMM server and nothing was changed.')

    # The form's three-state ask (blank is Automatic): nil for the absent
    # form, the boolean for a named one.
    def scvmm_tri_state(value)
      return nil if value.nil? || value.to_s.strip.empty?

      Foreman::Cast.to_bool(value)
    end

    # The form's owner options: the machine's current owners lead in their
    # failover priority order — a multi-select submits in DOM order, so an
    # untouched save submits the same list back — then the cluster's
    # remaining hosts.
    def scvmm_owner_choices(preferred, host_rows)
      current = Array(preferred).map(&:to_s).reject(&:empty?)
      remaining = Array(host_rows).map { |row| row[:name].to_s }.reject do |name|
        current.any? { |owner| owner.casecmp(name).zero? }
      end
      current + remaining
    end

    # The hosts of one cluster from rows that the caller has read, for the owner list of the edit
    # form.
    def scvmm_cluster_hosts(cluster_name, cluster_rows, host_rows)
      cluster = Array(cluster_rows).find { |row| row[:name].to_s.casecmp(cluster_name.to_s).zero? }
      return [] if cluster.nil?

      Array(host_rows).select { |row| row[:host_cluster_id].to_s.casecmp(cluster[:id].to_s).zero? }
    end

    # Checks the settings of a create against the cached fabric, before anything is changed.
    def scvmm_validate_settings!(attr)
      scvmm_validate_highly_available!(attr)
      scvmm_validate_preferred_owners!(attr, cluster_name: scvmm_create_cluster_name(attr))
    end

    # Adds the settings that differ from the machine. Refuses wrong memory limits, and changes that
    # need the machine off while it runs.
    def scvmm_settings_changes(changes, vm, attr)
      scvmm_tpm_change(changes, vm, attr)
      scvmm_dynamic_memory_changes(changes, vm, attr)
      scvmm_highly_available_changes(changes, vm, attr)
      scvmm_preferred_owner_changes(changes, vm, attr)
      scvmm_refuse_running_off_changes!(changes, vm)
    end

    private

    def scvmm_tpm_requested?(attr)
      scvmm_tri_state(attr[:tpm_enabled]) == true
    end

    # TPM off is sent only for a clone, which can inherit one from its template.
    def scvmm_tpm_create_value(attr)
      requested = scvmm_tri_state(attr[:tpm_enabled])
      return true if requested == true
      return false if requested == false && attr[:vm_template_id].present?

      nil
    end

    def scvmm_tpm_change(changes, vm, attr)
      requested = scvmm_tri_state(attr[:tpm_enabled])
      return if requested.nil?

      scvmm_refuse_tpm_generation!(vm.generation) if requested
      return if requested == Foreman::Cast.to_bool(vm.tpm_enabled)

      if requested && vm.respond_to?(:computer_name) && vm.computer_name.present?
        scvmm_validate_tpm_hosts!(vm_host: vm.computer_name)
      end

      changes[:tpm_enabled] = requested
    end

    def scvmm_refuse_tpm_generation!(generation)
      return if generation.to_s == '2' || generation.to_s.casecmp('uefi').zero?

      raise ForemanHyperv::OperationRefused, _(TPM_GENERATION_REFUSAL)
    end

    # Checks that the named host (or at least one host in the chosen scope) can host a vTPM.
    def scvmm_validate_tpm_hosts!(attr)
      host = attr[:vm_host].presence && scvmm_find_fabric(scvmm_hosts, :hosts, attr[:vm_host])
      if host
        reason = scvmm_host_tpm_ineligible_reason(host)
        return unless reason

        raise ForemanHyperv::OperationRefused,
              format(_(TPM_HOST_REFUSAL), value: ForemanHyperv::Text.sanitize(host[:name].to_s), reason: reason)
      elsif attr[:cloud_id].present? || attr[:host_group_id].present?
        hosts = scvmm_scope_hosts(attr)
        return if hosts.empty? || hosts.any? { |row| scvmm_host_tpm_ineligible_reason(row).nil? }

        scope = attr[:cloud_id].presence || attr[:host_group_id]
        raise ForemanHyperv::OperationRefused,
              format(_(TPM_SCOPE_REFUSAL), value: ForemanHyperv::Text.sanitize(scope.to_s))
      end
    end

    # Returns nil when the host supports vTPM (or does not report capability fields),
    # or a short operator-facing reason when the host cannot host a vTPM.
    def scvmm_host_tpm_ineligible_reason(host)
      platform = host[:virtualization_platform].to_s.strip
      if platform.present? && !platform.casecmp?('hyperv')
        return format(_('virtualization platform %{value} is not Hyper-V'),
                      value: ForemanHyperv::Text.sanitize(platform))
      end

      version = host[:hyper_v_version].to_s.strip
      major = Integer(version.split('.').first, 10, exception: false)
      if major && major < 10
        return format(_('Hyper-V version %{value} is below 10.0'),
                      value: ForemanHyperv::Text.sanitize(version))
      end

      status = host[:attestation_status].to_s.strip
      if status.casecmp?('failed')
        return format(_('host attestation status is %{value}'), value: ForemanHyperv::Text.sanitize(status))
      end

      state = host[:attestation_state].to_s.strip
      if %w[notsupported invalid].include?(state.downcase)
        return format(_('host attestation state is %{value}'), value: ForemanHyperv::Text.sanitize(state))
      end

      nil
    end

    def scvmm_mb(value)
      value.to_i / 1.megabyte
    end

    def scvmm_bound_mb(value)
      value.present? ? scvmm_mb(value) : nil
    end

    # High availability needs a clustered host (or one in the chosen scope) and a path on a
    # cluster shared volume; a blank path is picked by the create.
    def scvmm_validate_highly_available!(attr)
      return unless scvmm_tri_state(attr[:highly_available])

      host = attr[:vm_host].presence && scvmm_find_fabric(scvmm_hosts, :hosts, attr[:vm_host])
      if host
        refuse_ha_cluster!(host[:name]) if host[:host_cluster_id].blank?
      elsif attr[:cloud_id].present? || attr[:host_group_id].present?
        clustered = scvmm_scope_hosts(attr).any? { |row| row[:host_cluster_id].present? }
        refuse_ha_cluster!(attr[:cloud_id].presence || attr[:host_group_id]) unless clustered
      end
      scvmm_validate_ha_path!(attr)
    end

    def refuse_ha_cluster!(value)
      raise ForemanHyperv::OperationRefused,
            format(_(HA_CLUSTER_REFUSAL), value: ForemanHyperv::Text.sanitize(value.to_s))
    end

    def scvmm_validate_ha_path!(attr)
      path = attr[:placement_path].to_s.strip
      return if path.empty?

      roots = scvmm_storage_roots
      return if roots.empty?

      asked = normalize_windows_path(path).downcase
      return if roots.any? { |root| asked == root.downcase || asked.start_with?("#{root.downcase}\\") }

      raise ForemanHyperv::OperationRefused,
            format(_(HA_CSV_REFUSAL), value: ForemanHyperv::Text.sanitize(path))
    end

    # The ids of a host group and of every group below it.
    def scvmm_group_tree_ids(group)
      path = group[:path].to_s.downcase
      nested = scvmm_host_groups.select { |row| path.present? && row[:path].to_s.downcase.start_with?("#{path}\\") }
      [group, *nested].map { |row| row[:id].to_s.downcase }
    end

    # The hosts a rated scope can place on: the hosts of the group and of the
    # groups below it, or the cloud's host groups' hosts.
    def scvmm_scope_hosts(attr)
      group = attr[:host_group_id].presence && scvmm_find_fabric(scvmm_host_groups, :host_groups, attr[:host_group_id])
      if group
        ids = scvmm_group_tree_ids(group)
        return scvmm_hosts.select { |row| ids.include?(row[:host_group_id].to_s.downcase) }
      end

      cloud = attr[:cloud_id].presence && scvmm_find_fabric(scvmm_clouds, :clouds, attr[:cloud_id])
      return scvmm_hosts if cloud.nil?

      group_ids = scvmm_ids(cloud[:host_group_ids])
      scvmm_hosts.select { |row| group_ids.include?(row[:host_group_id].to_s.downcase) }
    end

    # The cluster a named host pins; a rated create names no cluster until the
    # pick lands, and the wire's own refusal is the honest answer there.
    def scvmm_create_cluster_name(attr)
      ref = attr[:vm_host].presence
      return nil unless ref

      host = scvmm_find_fabric(scvmm_hosts, :hosts, attr[:vm_host])
      return nil if host.nil? || host[:host_cluster_id].blank?

      cluster = scvmm_clusters.find { |row| row[:id].to_s.casecmp(host[:host_cluster_id].to_s).zero? }
      cluster && cluster[:name]
    end

    # The owners gate: no host named twice, every owner a host the fabric
    # names, and — when the cluster is known — every owner a host of it.
    def scvmm_validate_preferred_owners!(attr, cluster_name: nil)
      owners = scvmm_owner_list(attr[:preferred_owners])
      return if owners.empty?

      scvmm_refuse_duplicate_owners!(owners)
      rows = scvmm_hosts
      matched = owners.filter_map { |owner| rows.find { |row| row[:name].to_s.casecmp(owner).zero? } }
      refuse_owners!(owners) unless matched.size == owners.size
      return if cluster_name.blank?

      cluster = scvmm_clusters.find { |row| row[:name].to_s.casecmp(cluster_name.to_s).zero? }
      return if cluster.nil?

      outside = matched.any? { |row| !row[:host_cluster_id].to_s.casecmp(cluster[:id].to_s).zero? }
      refuse_owners!(owners) if outside
    end

    def scvmm_refuse_duplicate_owners!(owners)
      names = owners.map { |owner| owner.to_s.downcase }
      dupes = names.select.with_index { |name, index| names.index(name) != index }.uniq
      return if dupes.empty?

      raise ForemanHyperv::OperationRefused,
            format(_(OWNERS_DUPLICATE_REFUSAL), value: ForemanHyperv::Text.sanitize(dupes.join(', ')))
    end

    def refuse_owners!(owners)
      raise ForemanHyperv::OperationRefused,
            format(_(OWNERS_CLUSTER_REFUSAL), value: ForemanHyperv::Text.sanitize(owners.join(', ')))
    end

    def scvmm_owner_list(value)
      Array(value).map { |owner| owner.to_s.strip }.reject(&:empty?)
    end

    # The changed memory settings, in whole MB. A machine that reports no dynamic memory setting has
    # it off.
    def scvmm_dynamic_memory_changes(changes, vm, attr)
      keys = %i[memory_startup dynamic_memory_enabled memory_minimum memory_maximum]
      return unless keys.any? { |key| attr.key?(key) }

      scvmm_dynamic_memory_bounds!(attr, vm)
      if attr.key?(:dynamic_memory_enabled)
        enabled = scvmm_tri_state(attr[:dynamic_memory_enabled])
        changes[:dynamic_memory_enabled] = enabled if !enabled.nil? &&
                                                      enabled != Foreman::Cast.to_bool(vm.dynamic_memory_enabled)
      end
      scvmm_bound_changes(changes, vm, attr, :memory_minimum)
      scvmm_bound_changes(changes, vm, attr, :memory_maximum)
    end

    # Checks the submitted memory values, and those of the machine where none is submitted.
    def scvmm_dynamic_memory_bounds!(attr, vm)
      return unless Foreman::Cast.to_bool(attr.fetch(:dynamic_memory_enabled, vm.dynamic_memory_enabled))

      refuse_memory_out_of_bounds!(*%i[memory_startup memory_minimum memory_maximum].map do |key|
        attr.fetch(key) { vm.public_send(key) }
      end)
    end

    def scvmm_bound_changes(changes, vm, attr, key)
      return unless attr.key?(key) && attr[key].present?

      current = key == :memory_minimum ? vm.memory_minimum : vm.memory_maximum
      changes[key] = scvmm_mb(attr[key]) if scvmm_mb(attr[key]) != scvmm_mb(current)
    end

    # Blank means Automatic. Turning it on is refused for a machine that is on no cluster.
    def scvmm_highly_available_changes(changes, vm, attr)
      return unless attr.key?(:highly_available)

      value = scvmm_tri_state(attr[:highly_available])
      return if value.nil? || value == Foreman::Cast.to_bool(vm.highly_available)

      refuse_ha_cluster!(vm.host_cluster_name.presence || vm.name) if value && vm.host_cluster_name.blank?

      changes[:highly_available] = value
    end

    # An unchanged owner list is not checked, because nobody asked to change it.
    def scvmm_preferred_owner_changes(changes, vm, attr)
      return unless attr.key?(:preferred_owners)

      owners = scvmm_owner_list(attr[:preferred_owners])
      current = scvmm_owner_list(vm.preferred_owners)
      return if owners.map(&:downcase) == current.map(&:downcase)
      raise ForemanHyperv::OperationRefused, _(OWNERS_CLEAR_REFUSAL) if owners.empty?

      scvmm_validate_preferred_owners!(attr, cluster_name: vm.host_cluster_name)
      changes[:preferred_owners] = owners
    end

    # Refuses such a change on a running machine. An edit never stops one.
    def scvmm_refuse_running_off_changes!(changes, vm)
      return if changes.empty? || vm.state.to_s.casecmp('off').zero?

      keys = changes.keys & SCVMM_VM_OFF_KEYS
      return if keys.empty?

      raise ForemanHyperv::OperationRefused, format(_(VM_OFF_RUNNING_REFUSAL), keys: keys.join(', '))
    end
  end
end
