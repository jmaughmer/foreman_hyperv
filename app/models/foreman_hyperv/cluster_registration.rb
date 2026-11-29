# frozen_string_literal: true

module ForemanHyperv
  # What the page says a clustered machine is, and who may own it. The
  # instance list prints the node that ANSWERED the read, so a machine released
  # without deletion looks healthy there; the registration column, the HA
  # settings the form pre-fills, and the preferred-owners list all answer from
  # one cluster role read shared with the role mechanics instead — and all stay
  # display-only: no destroy or disk path reads any of it, because "no role" is
  # the answer that licenses removing disks. Included into Hyperv.
  module ClusterRegistration
    # The registration verdict for one listed machine. The instance list
    # printed only vm.computer_name — the node that ANSWERED — so a released
    # machine looked exactly like a healthy one (measured). The cluster's role
    # listing answers every machine on the page in one read, and the column
    # joins against that. DISPLAY only: the destructive gates keep their own proof.
    Registration = Struct.new(:state, :owner_node, :cluster_name, :auto_failback, keyword_init: true) do
      # The two states an operator acts on: released (delete it), degraded (verify).
      def warning?
        %i[clustered_storage_without_role unknown].include?(state)
      end

      def label
        case state
        when :clustered
          # The failback word rides only when the cluster REPORTED it — on a fog
          # without the contract, or a role whose property never arrived, the row is
          # the pre-contract text exactly. nil is not "off", and a column operators
          # trust never prints a claim it did not read.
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

    # See Registration. Public because the instance table calls it with the
    # compute resource as receiver. A machine with no id answers :unknown
    # rather than name-matched, and a raising cluster or unaskable fog likewise
    # :unknown — never a stand-alone verdict, where a stale "no role" would
    # invite deleting a clustered machine's disks.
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

    # What the cluster will DO about a machine — failover priority, automatic
    # failback, the failback window, the preferred owners — for the VM detail
    # page, riding the role objects the Registration column already joins
    # against.
    #
    # Display honesty: a documented number shows its word WITH the raw value;
    # an undocumented one shows raw; an attribute the cluster never sent is
    # Unknown; a fog without the contract says NOTHING — "Off" is a claim the
    # read never made. Nothing destructive reads any of this.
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
        # fog's own rule: 0 is off, any other value is some flavour of on — so an
        # unmapped nonzero says On, raw value beside it for the operator to see.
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
          # The sentinel's meaning is measured; the pair's UNIT is not — render raw.
          format(_('%{start}–%{end} (raw cluster values)'),
                 start: failback_window_start, end: failback_window_end)
        end
      end

      # The cluster's preferred owners for this role: a list of names is a
      # restricted preference; [] is the cluster's POSITIVE "no restricted list —
      # any node may own"; nil means the owner read FAILED, which is Unknown —
      # never "Any node", because a failed read cannot claim what is preferred.
      def preferred_owners_label
        return nil unless found?

        case preferred_node_names
        when nil then 'Unknown'
        when [] then 'Any node (no restriction)'
        else Array(preferred_node_names).join(', ') # join stringifies each name itself
        end
      end
    end

    # See HASettings. Public because the VM detail view calls it with the
    # resource as receiver. No id, no index entry, and a cluster that could not
    # answer (nil, :not_a_cluster) all answer :not_found, which renders the
    # section as silence.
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

    # Set the machine's preferred owners through fog's measured write (measured:
    # Set-ClusterOwnerNode -Owners sticks; [] clears through the one measured
    # spelling). Every name is membership-checked against the cluster's OWN node
    # list first — unreadable is unknown, not permission — and accepted names
    # are replaced by the cluster's own spelling, so the stored value, the
    # read-back and the form's options are the same strings. computer_name is
    # deliberately nil: owners are pure cluster state any node can answer for.
    # fog answers true only when its read-back proved the setting landed; its
    # refusals re-raise as OperationRefused, so callers fail rather than half-apply.
    def set_cluster_vm_preferred_owners(vm, owner_nodes)
      names = Array(owner_nodes).map { |node| node.to_s.strip }.reject(&:empty?)
      doubled = names.map(&:downcase).tally.select { |_node, count| count > 1 }.keys
      if doubled.any?
        raise ForemanHyperv::OperationRefused,
              format(_('preferred owners name the same node more than once (%{nodes}) matched ' \
                       'case-insensitively); the cluster keeps one entry per node, so list each node once'),
                     nodes: doubled.join(', '))
      end

      # An empty list names no node, so membership has nothing to check —
      # and a node read that fails must not refuse the one state that
      # carries no names at all.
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

    # The edit form's honest answer to "may I offer the Preferred owners
    # control, and with what selection". nil is the refuse — a stand-alone
    # endpoint, a closed write gate, a machine with no role, and a failed owner
    # read all render no control. Names come back SORTED: the browser submits
    # DOM order, core's change-detect compares a fresh read, and the cluster is
    # measured not to preserve case.
    def cluster_preferred_owners_for(vm)
      return nil unless cluster_endpoint?

      ha = cluster_ha_settings(vm)
      return nil unless ha.found?

      names = ha.preferred_node_names
      return nil unless names.is_a?(Array)

      names.sort
    end

    # The edit form's Preferred owners list, applied by save_vm. A fog that
    # cannot write owners refuses a key that did arrive; a machine with no role
    # is left alone — the key outlived a role removed outside Foreman. A
    # selection EQUAL to the cluster's answer spends no write (case-insensitive);
    # an unknown current state cannot disprove change, so the write is attempted
    # and fog's read-back decides — see set_cluster_vm_preferred_owners.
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
