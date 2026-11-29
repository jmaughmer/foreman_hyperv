# frozen_string_literal: true

module ForemanHyperv
  # What the page says a clustered machine is, and who may own it.
  #
  # A clustered machine's row on the instance page is a verdict the cluster's
  # own role listing answers, not a restatement of the instance list: the list
  # prints the node that ANSWERED the read, and a machine released without
  # deletion looks healthy there. So the registration column, the HA settings
  # the form pre-fills, and the preferred-owners list the edit form submits all
  # join against one cluster role read shared with the role mechanics — and all
  # of them stay display-only: no destroy or disk path reads any of it, because
  # "no role" is the answer that licenses removing disks and a page render is
  # not a basis for deleting them.
  #
  # Preferred owners are applied by save-time code that reads back what the
  # cluster now says rather than trusting the write, and the list it offers is
  # sorted because the browser submits DOM order and core's change-detect
  # compares against a fresh read.
  #
  # Included into ForemanHyperv::Hyperv: the four page-facing methods are public
  # (views and controllers call them); applying submitted owners stays private
  # on the model and reads the role index through ClusterRoles.
  module ClusterRegistration

    # The registration verdict for one listed machine.
    #
    # The instance list printed only vm.computer_name, which is the node that
    # ANSWERED the read: a clustered machine's owner is whichever node holds it
    # now, and a machine the cluster released without deleting it looks, on that
    # list, exactly like a healthy one (measured: the operator released a
    # machine through Failover Cluster Manager and the row kept reading as a
    # machine that belonged there). The cluster's own role listing answers the
    # question for every machine on the page in one read, so the column joins
    # against that.
    #
    # This is a display verdict only. No destroy or disk path reads it — the
    # destructive gates keep their own fresh, per-machine role proof, because
    # "no role" is the answer that licenses removing disks and one page render's
    # memory of the cluster is not a basis for deleting them.
    Registration = Struct.new(:state, :owner_node, :cluster_name, :auto_failback, keyword_init: true) do
    # The two states an operator acts on: the release-without-delete (delete
    # it), and the answer too degraded to trust (verify before deleting).
      def warning?
        %i[clustered_storage_without_role unknown].include?(state)
      end

      def label
        case state
        when :clustered
    # The failback word rides only when the cluster REPORTED it —
    # on a fog without the contract, or a role whose property never
    # arrived, the row is the exact pre- text. nil is not "off",
    # and a column that operators trust never prints a claim it did
    # not read.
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
    # compute resource as receiver. A machine with no id is answered:unknown
    # rather than name-matched: the name join exists for a role whose
    # undocumented id field came back empty, not for a machine the page cannot
    # key, and a column that tells an operator what is safe to delete earns
    # trust by never guessing. A cluster that raises, and a fog that cannot be
    # asked at all, are likewise:unknown — never stand-alone verdicts, which is
    # where a stale "no role" would invite deleting a clustered machine's disks.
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

    # What the cluster will DO about a machine — failover priority,
    # automatic failback, the failback window — for the VM detail page. The
    # values ride the role objects the Registration column already joins
    # against, so the section costs the page no round trip the listing does
    # not already pay. adds the fourth row: the cluster's PREFERRED
    # OWNERS for this role, which the same role read now carries.
    #
    # Display honesty, the rules the labels enforce: a documented number is
    # shown as its documented word WITH the raw value the cluster actually
    # answered; an undocumented number is shown raw, never mapped by guess;
    # an attribute the cluster never sent is Unknown; and a fog without the
    # contract says NOTHING — the silence rule, because "Off" (or
    # "Any node") is a claim the read never made. The maps and the window
    # sentinel are grounded against the live cluster, not folklore, and
    # the owner row's three states — names, the unset [], and a failed read —
    # are three different claims measured on CLUSTER01, kept that far
    # apart here. Nothing destructive reads any of this: the knobs are
    # changed in Failover Cluster Manager until a failover-safe write path
    # exists.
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
    # fog's own rule for this property: 0 is off, any other value is
    # some flavour of on — so an unmapped nonzero says On, with its raw
    # value beside it for the operator to see the map did not know it.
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
    # The sentinel's meaning is measured; the pair's UNIT is not —
    # so a real window renders exactly what the cluster said.
          format(_('%{start}–%{end} (raw cluster values)'),
                 start: failback_window_start, end: failback_window_end)
        end
      end

    # The cluster's preferred owners for this role. The three
    # states CLUSTER01 answers are three different claims, and the
    # label keeps them that far apart: a list of names is a restricted
    # preference and says the names; [] is the cluster's own POSITIVE "no
    # restricted list — any node may own" answer; and nil means this
    # group's owner read FAILED, which is Unknown — never "Any node",
    # because a read that failed cannot claim what the cluster prefers.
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
    # compute resource as receiver, exactly like vm_registration. The lookups
    # and the index states are the Registration column's own: a machine with
    # no id, a machine the index does not carry, and a cluster that could not
    # answer (nil,:not_a_cluster) all answer:not_found, which renders the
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

    # Set the machine's preferred owners — the nodes the cluster may
    # run it on — through fog's measured write (measured: the cmdlet is
    # Set-ClusterOwnerNode -Owners and the write sticks; [] clears through the
    # one measured clear spelling). Every name is membership-checked against
    # the cluster's OWN node list first: a name this side cannot point at in
    # the cluster's answer has no business being dialled, and a node list that
    # cannot be read is unknown, not permission. Accepted names are replaced by
    # the cluster's own spelling of them, so the stored value, the read-back,
    # and the form's option list are the same strings (the cluster is measured
    # not to preserve case).
    #
    # computer_name is deliberately nil: preferred owners are pure cluster
    # state — any node's cluster service answers for the whole cluster, which
    # is how the role read already reaches machines owned by other nodes —
    # while a node-routed name on the endpoint client walks straight into the
    # trap (the endpoint's set never registered that name).
    #
    # fog answers true only when its own read-back proved the setting landed;
    # its refusals (RolePropertyWriteRefused carrying the cluster's words,
    # ClusterRoleNotFound for a machine with no role) are re-raised as the
    # plugin's own OperationRefused, unchanged in what they say, so every
    # caller — the edit save above all — fails on a refused setting rather
    # than half-applying an edit.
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

    # The edit form's honest answer to "may I offer the Preferred
    # owners control, and with what selection". nil is the refuse — a
    # stand-alone endpoint (asked BEFORE any role read, the gate's own
    # answer), a fog whose write gate is closed, a machine the cluster
    # carries no role for, and an owner read that failed all render no
    # control, because each of them would offer a selection the form cannot
    # claim to show. The names come back SORTED: the option DOM order is what
    # the browser submits and what core's change-detect compares against the
    # fresh read, so both sides must be canonical without the cluster having
    # preserved anything (measured: it does not).
    def cluster_preferred_owners_for(vm)
      return nil unless cluster_endpoint?

      ha = cluster_ha_settings(vm)
      return nil unless ha.found?

      names = ha.preferred_node_names
      return nil unless names.is_a?(Array)

      names.sort
    end

    # The edit form's Preferred owners list, applied by save_vm.
    # The silences and the one early refusal:
    # * a fog that cannot write owners refuses a key that did arrive (the
    # rule beside the failback checkbox: never silently drop what
    # the operator sent) — the form would not have offered the control,
    # so an arriving key came from an API-shaped compute_attributes;
    # * a machine the cluster carries no role for is left alone, not
    # refused: the control renders only on a clustered machine, so a key
    # with no role behind it is an attribute that outlived a role removed
    # outside Foreman, and every later save must not brick on it;
    # * a selection EQUAL to the cluster's answer spends no write — names
    # compared case-insensitively because the cluster is measured 
    # not to preserve the case it was handed; a current state that is
    # unknown (nil) cannot disprove change, so the write is
    # attempted and fog's own read-back decides whether it landed.
    # The write itself carries every remaining decision (membership,
    # canonicalisation, the cluster's refusals) — see
    # set_cluster_vm_preferred_owners.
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
