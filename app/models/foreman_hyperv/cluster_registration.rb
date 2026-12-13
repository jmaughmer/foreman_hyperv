# frozen_string_literal: true

module ForemanHyperv
  # What the page says a clustered machine is, and who may own it. Besides the
  # page's answers the module holds the preferred-owners write path
  # (set_cluster_vm_preferred_owners / apply_preferred_owners, the save path's
  # owners key). No destroy or disk path reads any of it, because "no role" is
  # the answer that licenses removing disks.
  module ClusterRegistration
    # The registration verdict for one listed machine, joined against one cluster role read.
    Registration = Struct.new(:state, :owner_node, :cluster_name, :auto_failback, keyword_init: true) do
      def label
        case state
        when :clustered
          parts = [_('Clustered'), cluster_name.presence,
                   owner_node.presence && format(_('owner %{node}'), node: owner_node)]
          unless auto_failback.nil?
            parts << format(_('automatic failback %{state}'), state: auto_failback ? _('on') : _('off'))
          end
          parts.compact.join(' — ')
        when :clustered_storage_without_role then _('Cluster storage, no cluster role')
        when :standalone then format(_('Stand-alone on %{node}'), node: owner_node)
        when :standalone_no_cluster then _('Stand-alone')
        else _('Unknown')
        end
      end
    end

    # Preferred owners name nodes on a role; with no readable role to own them,
    # an edit that names owners refuses rather than vanishing.
    OWNERS_ROLE_UNKNOWN_REFUSAL =
      N_('Preferred owners were not changed: no readable cluster role was found for this virtual machine, ' \
         'and the edit is refused rather than silently dropped')

    # Failback is a property of the cluster role: an edit naming it for a
    # machine the cluster reports no role for refuses — there is nothing to
    # set it on, and the ask must not vanish.
    FAILBACK_EDIT_REFUSAL =
      N_('Automatic failback was asked for a machine that carries no cluster ' \
         'role the cluster reports: failback is a property of the role, so ' \
         'there is nothing to set it on. The machine must be clustered with a ' \
         'role of its own. Nothing was changed.')

    # No id, a raising cluster, or an unaskable fog answer :unknown — never a stand-alone verdict.
    def vm_registration(vm)
      return scvmm_registration(vm) if scvmm_management?

      return Registration.new(state: :unknown) if vm.id.blank?

      roles = cluster_role_index
      return Registration.new(state: :unknown) if roles.nil?
      return Registration.new(state: :standalone_no_cluster, owner_node: reading_node(vm)) if roles == :not_a_cluster

      role = roles[vm.id.to_s.downcase] || roles["#{ClusterRoles::ROLE_NAME_PREFIX}#{vm.name}"]
      if role
        failback = role.auto_failback
        return Registration.new(state: :clustered, owner_node: role.owner_node,
                                cluster_name: endpoint_cluster&.name, auto_failback: failback)
      end

      if vm.path.to_s.include?('\\ClusterStorage\\')
        Registration.new(state: :clustered_storage_without_role, owner_node: reading_node(vm))
      else
        Registration.new(state: :standalone, owner_node: reading_node(vm))
      end
    end

    # The SCVMM verdict: the machine's own row answers clustered or not, and
    # the cached fabric names the cluster and the hosting node — zero extra
    # reads, the direct role listing never rides this page. A machine the
    # fabric cannot place answers the bare stand-alone, never a guessed node.
    def scvmm_registration(vm)
      return Registration.new(state: :unknown) if vm.id.blank?

      host = scvmm_host_row_for_vm(vm)
      node = host&.fetch(:computer_name, nil).presence
      if vm.is_clustered
        Registration.new(state: :clustered, owner_node: node, cluster_name: scvmm_cluster_name_for_host(host))
      elsif node
        Registration.new(state: :standalone, owner_node: node)
      else
        Registration.new(state: :standalone_no_cluster)
      end
    end

    # What the cluster will DO about a machine: documented numbers show their word with the raw value.
    HASettings = Struct.new(:state, :priority, :auto_failback_type, :failback_window_start, :failback_window_end,
                            :preferred_node_names,
                            keyword_init: true) do
      def found?
        state == :found
      end

      def priority_label
        return nil unless found?

        case priority
        when nil then _('Unknown')
        when 0 then _('None (0)')
        when 1_000 then _('Low (1000)')
        when 2_000 then _('Medium (2000)')
        when 3_000 then _('High (3000)')
        else priority.to_s
        end
      end

      def auto_failback_label
        return nil unless found?

        case auto_failback_type
        when nil then _('Unknown')
        when 0 then _('Off (0)')
        when 1 then _('On (1)')
        when 2 then _('On, in failback window (2)')
        else format(_('On (%{type})'), type: auto_failback_type)
        end
      end

      def failback_window_label
        return nil unless found?

        if failback_window_start.nil? || failback_window_end.nil?
          _('Unknown')
        elsif failback_window_start == ForemanHyperv::Hyperv::FAILBACK_WINDOW_DISABLED ||
              failback_window_end == ForemanHyperv::Hyperv::FAILBACK_WINDOW_DISABLED
          _('None')
        else
          format(_('%{start}–%{end} (raw cluster values)'),
                 start: failback_window_start, end: failback_window_end)
        end
      end

      # [] is the cluster's positive "no restricted list"; nil is a failed read, never "Any node".
      def preferred_owners_label
        return nil unless found?

        case preferred_node_names
        when nil then _('Unknown')
        when [] then _('Any node (no restriction)')
        else Array(preferred_node_names).join(', ')
        end
      end
    end

    def cluster_ha_settings(vm)
      return HASettings.new(state: :not_found) if vm.id.blank?
      # A resource already known stand-alone has no cluster roles to show;
      # the short-circuit keeps the VM Show page off the probe and the flap
      # pause entirely. A cold verdict still probes once, memoised.
      return HASettings.new(state: :not_found) if cached_cluster_verdict == false

      roles = cluster_role_index
      return HASettings.new(state: :not_found) if roles.nil? || roles == :not_a_cluster

      role = roles[vm.id.to_s.downcase] || roles["#{ClusterRoles::ROLE_NAME_PREFIX}#{vm.name}"]
      return HASettings.new(state: :not_found) unless role

      attrs = role.attributes
      HASettings.new(state: :found,
                     priority: attrs[:priority],
                     auto_failback_type: attrs[:auto_failback_type],
                     failback_window_start: attrs[:failback_window_start],
                     failback_window_end: attrs[:failback_window_end],
                     preferred_node_names: attrs[:preferred_node_names])
    end

    # Names are membership-checked against the cluster's node list; fog's refusals re-raise as OperationRefused.
    def set_cluster_vm_preferred_owners(vm, owner_nodes)
      names = Array(owner_nodes).map { |node| node.to_s.strip }.reject(&:empty?)
      doubled = names.map(&:downcase).tally.select { |_node, count| count > 1 }.keys
      if doubled.any?
        raise ForemanHyperv::OperationRefused.new(
          _('preferred owners name the same node more than once (%{nodes}) matched ' \
            'case-insensitively); the cluster keeps one entry per node, so list each node once'),
          nodes: sanitize_text(doubled.join(', '))
        )
      end

      canonical =
        if names.empty?
          []
        else
          nodes = cluster_node_names
          if nodes.nil?
            raise ForemanHyperv::OperationRefused,
                  _('the cluster node list could not be read, so no owner name could be checked against it; ' \
                    'unknown nodes are not permission to write')
          end

          names.map do |node|
            known = nodes.find { |candidate| candidate.casecmp(node).zero? }
            next known if known

            raise ForemanHyperv::OperationRefused.new(
              _('the cluster has no node named %<node>s: preferred owners must be nodes this ' \
                'compute resource reports'),
              node: sanitize_text(node)
            )
          end
        end

      client.set_cluster_virtual_machine_role_owner_nodes(id: vm.id, owner_nodes: canonical, computer_name: nil)
    rescue Fog::Hyperv::Errors::RolePropertyWriteRefused, Fog::Hyperv::Errors::ClusterRoleNotFound => e
      # fog's own refusal text rides as-is: it is not a template this plugin
      # owns, so it is sanitized (no % left to crash the message read) rather
      # than wrapped in a refusal template of our own.
      raise ForemanHyperv::OperationRefused, sanitize_text(e.message.to_s)
    end

    # nil is the refuse: stand-alone endpoint, closed gate, no role, or failed owner read.
    # The list rides the cluster's stored order — the first entry is the highest
    # failover priority — so the form and the change-detect both compare against
    # the cluster's own answer.
    def cluster_preferred_owners_for(vm)
      return nil unless cluster_endpoint?

      ha = cluster_ha_settings(vm)
      return nil unless ha.found?

      ha.preferred_node_names if ha.preferred_node_names.is_a?(Array)
    end

    # The owners control's option list, ordered so the cluster's current
    # priority reads top-down: the owned nodes first in their stored order,
    # then the cluster's remaining nodes as the node list gives them. The
    # control is a multi-select and a browser submits it in DOM order, so this
    # order is also the order an untouched save submits — the write path
    # compares against that order, and the two lists must not drift.
    def cluster_owner_choices(preferred, node_names)
      return nil if node_names.nil?

      owned = Array(preferred).filter_map { |name| node_names.find { |node| node.casecmp(name.to_s).zero? } }
      (owned + (node_names - owned)).uniq
    end

    # A selection equal to the cluster's answer spends no write (case-
    # insensitive). The list is an ORDERED priority — the cluster fails owners
    # over in the order it stores them — so a reordering is a change even when
    # it names the same nodes; the form's option list rides the same order
    # (cluster_owner_choices), so an untouched save submits equal.
    def apply_preferred_owners(vm, submitted)
      names = Array(submitted).map { |node| node.to_s.strip }.reject(&:empty?)
      ha = cluster_ha_settings(vm)
      unless ha.found?
        # A submission that names owners must not vanish: a failed role read
        # refuses, and a confident stand-alone endpoint has no role to own.
        roles = cluster_role_index
        if names.any? && (roles.nil? || roles == :not_a_cluster)
          raise ForemanHyperv::OperationRefused, OWNERS_ROLE_UNKNOWN_REFUSAL
        end

        return
      end

      current = ha.preferred_node_names
      return if current.is_a?(Array) && names.map(&:downcase) == current.map { |node| node.to_s.downcase }

      set_cluster_vm_preferred_owners(vm, names)
    end

    # The edit-time failback ask, after the save so a refusal never half-writes
    # a machine setting. Failback is a direct-cluster property: the SCVMM fabric
    # carries its own HA ask, and a machine the cluster reports no role for has
    # no failback setting to change — the ask refuses there.
    def apply_auto_failback(vm, value)
      registration = scvmm_management? ? nil : vm_registration(vm)
      unless registration&.state == :clustered
        raise ForemanHyperv::OperationRefused, FAILBACK_EDIT_REFUSAL
      end

      asked = Foreman::Cast.to_bool(value)
      return if registration.auto_failback == asked

      set_cluster_vm_auto_failback(vm, asked)
    end

    def set_cluster_vm_auto_failback(vm, asked)
      client.set_cluster_virtual_machine_role_auto_failback(id: vm.id, auto_failback: asked, computer_name: nil)
    rescue Fog::Hyperv::Errors::RolePropertyWriteRefused, Fog::Hyperv::Errors::ClusterRoleNotFound => e
      # fog's own refusal text rides as-is: it is not a template this plugin
      # owns, so it is sanitized rather than wrapped in a refusal of our own.
      raise ForemanHyperv::OperationRefused, sanitize_text(e.message.to_s)
    end
  end
end
