# frozen_string_literal: true

module ForemanHyperv
  # What the page says a clustered machine is, and who may own it. All of it is
  # display-only: no destroy or disk path reads any of it, because "no role" is
  # the answer that licenses removing disks.
  module ClusterRegistration
    # The registration verdict for one listed machine, joined against one cluster role read.
    Registration = Struct.new(:state, :owner_node, :cluster_name, :auto_failback, keyword_init: true) do
      def warning?
        %i[clustered_storage_without_role unknown].include?(state)
      end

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

    # No id, a raising cluster, or an unaskable fog answer :unknown — never a stand-alone verdict.
    def vm_registration(vm)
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
        when nil then 'Unknown'
        when [] then 'Any node (no restriction)'
        else Array(preferred_node_names).join(', ')
        end
      end
    end

    def cluster_ha_settings(vm)
      return HASettings.new(state: :not_found) if vm.id.blank?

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
        raise ForemanHyperv::OperationRefused,
              format(_('preferred owners name the same node more than once (%{nodes}) matched ' \
                       'case-insensitively); the cluster keeps one entry per node, so list each node once'),
                     nodes: doubled.join(', '))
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
            nodes.find { |known| known.casecmp(node).zero? } ||
              raise(ForemanHyperv::OperationRefused,
                    "the cluster has no node named #{node}: preferred owners must be nodes this " \
                    'compute resource reports')
          end
        end

      client.set_cluster_virtual_machine_role_owner_nodes(id: vm.id, owner_nodes: canonical, computer_name: nil)
    rescue Fog::Hyperv::Errors::RolePropertyWriteRefused, Fog::Hyperv::Errors::ClusterRoleNotFound => e
      raise ForemanHyperv::OperationRefused, e.message.to_s
    end

    # nil is the refuse: stand-alone endpoint, closed gate, no role, or failed owner read.
    def cluster_preferred_owners_for(vm)
      return nil unless cluster_endpoint?

      ha = cluster_ha_settings(vm)
      return nil unless ha.found?

      names = ha.preferred_node_names
      return nil unless names.is_a?(Array)

      names.sort
    end

    # A selection equal to the cluster's answer spends no write (case-insensitive).
    def apply_preferred_owners(vm, submitted)
      ha = cluster_ha_settings(vm)
      return unless ha.found?

      names = Array(submitted).map { |node| node.to_s.strip }.reject(&:empty?)
      current = ha.preferred_node_names
      return if current.is_a?(Array) &&
                names.map(&:downcase).sort == current.map { |node| node.to_s.downcase }.sort

      set_cluster_vm_preferred_owners(vm, names)
    end
  end
end
