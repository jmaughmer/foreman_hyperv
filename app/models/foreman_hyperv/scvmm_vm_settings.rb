# frozen_string_literal: true

module ForemanHyperv
  # The machine settings the SCVMM control plane carries beyond the direct
  # twin: dynamic memory, the high-availability ask, and the preferred owners.
  # The create gates every ask against the cached fabric before any wire; the
  # edit diffs the machine's own row and refuses the VM-off settings on a
  # running machine — the wire applies them only while off, and an edit never
  # auto-stops.
  module ScvmmVMSettings
    extend ActiveSupport::Concern

    # The settings the wire applies only while the machine is OFF: a change
    # riding a running machine refuses, naming the setting — never an
    # auto-stop.
    SCVMM_VM_OFF_KEYS = %i[
      dynamic_memory_enabled memory_minimum memory_maximum highly_available preferred_owners
    ].freeze

    DYNAMIC_MEMORY_BOUNDS_REFUSAL =
      N_('Dynamic memory needs the startup memory between its minimum and maximum (%{minimum} MB .. ' \
         '%{maximum} MB); the machine\'s startup memory is %{startup} MB. Nothing was asked of the ' \
         'SCVMM server and nothing was changed.')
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

    # The fabric's hosts of one cluster, for the edit form's owner list. The
    # caller rides the already-read fabric rows: a degraded form never
    # re-dials.
    def scvmm_cluster_hosts(cluster_name, cluster_rows, host_rows)
      cluster = Array(cluster_rows).find { |row| row[:name].to_s.casecmp(cluster_name.to_s).zero? }
      return [] if cluster.nil?

      Array(host_rows).select { |row| row[:host_cluster_id].to_s.casecmp(cluster[:id].to_s).zero? }
    end

    # The create gate: every ask is checked against the cached fabric before
    # any wire runs — a refusal names the ask, and nothing is changed.
    def scvmm_validate_settings!(attr)
      scvmm_validate_dynamic_memory!(attr)
      scvmm_validate_highly_available!(attr)
      scvmm_validate_preferred_owners!(attr, cluster_name: scvmm_create_cluster_name(attr))
    end

    # The edit's settings changes: each named key diffs the machine's own row,
    # the bounds gate re-checks the effective values, and the VM-off rule
    # refuses a change riding a running machine.
    def scvmm_settings_changes(changes, vm, attr)
      scvmm_dynamic_memory_changes(changes, vm, attr)
      scvmm_highly_available_changes(changes, vm, attr)
      scvmm_preferred_owner_changes(changes, vm, attr)
      scvmm_refuse_running_off_changes!(changes, vm)
    end

    private

    # The whole-MB conversion the wire's own parameter names carry (the rows
    # answer bytes).
    def scvmm_mb(value)
      value.to_i / ScvmmLifecycle::BYTES_PER_MB
    end

    # The MB-or-nothing conversion the create intent's bound keys carry.
    def scvmm_bound_mb(value)
      value.present? ? scvmm_mb(value) : nil
    end

    # The create's dynamic memory gate: the startup sits between the minimum
    # and the maximum whenever the enabled form is asked.
    def scvmm_validate_dynamic_memory!(attr)
      return unless Foreman::Cast.to_bool(attr[:dynamic_memory_enabled])

      startup = scvmm_mb(attr[:memory_startup])
      minimum = scvmm_mb(attr[:memory_minimum])
      maximum = scvmm_mb(attr[:memory_maximum])
      return if startup.between?(minimum, maximum)

      raise ForemanHyperv::OperationRefused,
            format(_(DYNAMIC_MEMORY_BOUNDS_REFUSAL), minimum: minimum, maximum: maximum, startup: startup)
    end

    # The high-availability gate: a named host must sit in a failover cluster,
    # a rated scope must name one clustered host for the pick to land on, and
    # a named placement path must sit on a cluster shared volume the fabric
    # names. A blank path rides the create's own auto-placement, which picks a
    # CSV for a clustered host.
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

    # The edit's dynamic memory changes: the enabled ask diffs as a boolean (a
    # nil row reads as false, so a replayed false is no change), and the bounds
    # pair rides in whole MB when named.
    def scvmm_dynamic_memory_changes(changes, vm, attr)
      return unless %i[dynamic_memory_enabled memory_minimum memory_maximum].any? { |key| attr.key?(key) }

      scvmm_dynamic_memory_bounds!(attr, vm)
      if attr.key?(:dynamic_memory_enabled)
        enabled = scvmm_tri_state(attr[:dynamic_memory_enabled])
        changes[:dynamic_memory_enabled] = enabled if !enabled.nil? &&
                                                      enabled != Foreman::Cast.to_bool(vm.dynamic_memory_enabled)
      end
      scvmm_bound_changes(changes, vm, attr, :memory_minimum)
      scvmm_bound_changes(changes, vm, attr, :memory_maximum)
    end

    # The bounds gate on the edit's effective values: the submission's named
    # keys ride over the machine's row.
    def scvmm_dynamic_memory_bounds!(attr, vm)
      return unless Foreman::Cast.to_bool(attr.fetch(:dynamic_memory_enabled, vm.dynamic_memory_enabled))

      startup = scvmm_mb(attr.key?(:memory_startup) ? attr[:memory_startup] : vm.memory_startup)
      minimum = scvmm_mb(attr.key?(:memory_minimum) ? attr[:memory_minimum] : vm.memory_minimum)
      maximum = scvmm_mb(attr.key?(:memory_maximum) ? attr[:memory_maximum] : vm.memory_maximum)
      return if startup.between?(minimum, maximum)

      raise ForemanHyperv::OperationRefused,
            format(_(DYNAMIC_MEMORY_BOUNDS_REFUSAL), minimum: minimum, maximum: maximum, startup: startup)
    end

    def scvmm_bound_changes(changes, vm, attr, key)
      return unless attr.key?(key) && attr[key].present?

      current = key == :memory_minimum ? vm.memory_minimum : vm.memory_maximum
      changes[key] = scvmm_mb(attr[key]) if scvmm_mb(attr[key]) != scvmm_mb(current)
    end

    # The edit's high-availability change: blank is Automatic (the ask is
    # absent), and the true form refuses on a machine the fabric places on no
    # cluster.
    def scvmm_highly_available_changes(changes, vm, attr)
      return unless attr.key?(:highly_available)

      value = scvmm_tri_state(attr[:highly_available])
      return if value.nil? || value == Foreman::Cast.to_bool(vm.highly_available)

      refuse_ha_cluster!(vm.host_cluster_name.presence || vm.name) if value && vm.host_cluster_name.blank?

      changes[:highly_available] = value
    end

    # The edit's owner change: an unchanged list rides no write — validating
    # it would refuse a state the operator never asked to change — and a
    # changed list is gated on the cluster the machine's own row names.
    def scvmm_preferred_owner_changes(changes, vm, attr)
      return unless attr.key?(:preferred_owners)

      owners = scvmm_owner_list(attr[:preferred_owners])
      current = scvmm_owner_list(vm.preferred_owners)
      return if owners.map(&:downcase) == current.map(&:downcase)
      raise ForemanHyperv::OperationRefused, _(OWNERS_CLEAR_REFUSAL) if owners.empty?

      scvmm_validate_preferred_owners!(attr, cluster_name: vm.host_cluster_name)
      changes[:preferred_owners] = owners
    end

    # The VM-off rule: a named VM-off change riding a running machine refuses
    # before any wire — the wire applies these only while off, and an edit
    # never auto-stops.
    def scvmm_refuse_running_off_changes!(changes, vm)
      return if changes.empty? || vm.state.to_s.casecmp('off').zero?

      keys = changes.keys & SCVMM_VM_OFF_KEYS
      return if keys.empty?

      raise ForemanHyperv::OperationRefused, format(_(VM_OFF_RUNNING_REFUSAL), keys: keys.join(', '))
    end
  end
end
