# frozen_string_literal: true

module ForemanHyperv
  # Where a machine may be placed, checked against what the hypervisor named.
  #
  # computer_name must be a host the endpoint reported or a node on the cluster's
  # own unfiltered node list; cluster_name must be in the cached cluster listing;
  # a volume must be one of that cluster's shared volumes AND placeable storage —
  # the volumes a cluster reports and the volumes this plugin will put a machine
  # on are not the same set, and the difference is why an excluded volume is
  # named with its reason rather than dropped from a dropdown in silence. Every
  # membership test is answered by a read the user's string never enters, and a
  # read that cannot be had refuses rather than permitting.
  #
  # Included into ForemanHyperv::Hyperv: these stay private on the model and read
  # the cached inventory, the node clients and the log through it.
  module ClusterPlacement

    # The cluster resource states the capacity projection was MEASURED
    # to answer (measured): 2 = Online, 3 = Offline.
    # Anything else — including silence — is excluded from placement storage
    # WITH A REASON, never treated as either ('s own rule, passed through
    # uninterpreted by fog on purpose).
    VOLUME_STATE_ONLINE = 2
    VOLUME_STATE_OFFLINE = 3

    # The two ways a placement read can say "not this volume" and mean
    # different things. A volume the cluster ANSWERS but does not offer (it is
    # offline, stateless, or answers no mount path) gets its exclusion named —
    # the operator picked a real volume and deserves to hear why the cluster
    # declined it. A volume never answered at all keeps the membership refusal
    # word for word, because that is a different fact.
    STORAGE_EXCLUDED_REFUSAL =
      N_('Refusing to place a disk on the shared volume %<volume>s: %<reason>s. ' \
         'It is a volume of this cluster but not placement storage; nothing was ' \
         'asked of the host.')
    # The chosen storage answering no mount path is the one shape where the
    # create used to GUESS: `storage&.id || hypervisor.virtual_machine_path`
    # fell through to the node's local disk — off the CSV for a clustered
    # machine — and [nil, name].join('\\') named the disk folder relatively
    # (the read-side shape). Both guesses are refusals now.
    STORAGE_BLANK_PATH_REFUSAL =
      N_('Refusing to place the virtual machine on the shared volume ' \
         '%<volume>s: the volume answers no mount path, and no config path ' \
         'or disk folder may be guessed from its name — a guessed path lands ' \
         'the files on one node’s local disk, off the cluster. Nothing was ' \
         'asked of the host and nothing was created.')
    # The switch the machine asks for, named by the node that
    # would own it, WITH that node's answer — the create used to reach fog and
    # hear only "No Ethernet switch could be found matching the specified
    # criteria" after the machine already existed (measured, fog measured).
    NIC_SWITCH_NOT_ON_NODE_REFUSAL =
      N_('Refusing to attach the virtual machine to the switch %<switch>s: ' \
         'the node %<node>s answers a completed switch read that does not ' \
         'include it (that node answers: %<present>s). Nothing was asked of ' \
         'the host and nothing was created.')

    private

    # Where a machine (or a disk of one) is asked to go, checked against what
    # the hypervisor itself named — never by asking the hypervisor about the
    # string. computer_name must be the endpoint host, the name the host gives
    # itself, or a name on the cluster's unfiltered Get-ClusterNode list;
    # cluster_name must be a member of the cached cluster listing; a volume's
    # datastore must be one of that cluster's shared volumes. The character
    # structural gate already ran (InputValidation is the first act at every site),
    # so the strings reaching the fog reads below are ours, not the user's, and
    # every read is unfiltered — a membership read IS a fog call, and it is the
    # one the user's string never enters.
    #
    # Fail closed: a membership read that does not answer refuses the
    # operation. Falling back to "probably fine" is how a machine gets placed
    # somewhere nobody checked.
    def validate_placement!(attr)
    # Form hashes arrive with string keys and API hashes with symbols; the
    # membership reads below are keyed by symbol either way.
      attr = attr.to_hash.deep_symbolize_keys if attr.respond_to?(:to_hash)

      computer = attr[:computer_name].presence
      if computer && placement_target_names.none? { |host| host == computer.to_s.downcase }
        raise ForemanHyperv::OperationRefused,
              _('Refusing to place a machine on a computer this compute resource has not seen its own ' \
                'host or cluster report; nothing was asked of the host with that name')
      end

      cluster_name = attr[:cluster_name].presence
      if cluster_name && cluster_named(cluster_name).nil?
        raise ForemanHyperv::OperationRefused,
              _('Refusing to place a machine in a cluster this compute resource has not read from its ' \
                'endpoint; nothing was asked of the host with that name')
      end

    # The switch ask is placement too — the name must live
    # on the node that will own the machine. Runs after both membership
    # checks so the node and cluster names below are already proven members.
      validate_nic_switches_on_node!(attr)

    #.presence, not bare truthiness — the form's blank option
    # submits '' and an empty instruction is the ABSENCE of an instruction
    # (placement takes its first offered volume), not a volume named ''.
      asked_volumes = nested_attributes_for(:volumes, attr[:volumes_attributes])
                      .filter_map { |vol| vol[:datastore].presence }
      return if asked_volumes.empty?

      cluster = cluster_name ? cluster_named(cluster_name) : endpoint_cluster
      offered, excluded = placement_storage_domains(cluster)
      asked_volumes.each do |asked|
        next if offered.any? { |domain| domain.name == asked || domain.id == asked }

    # Two different facts, two different refusals: a volume the cluster
    # ANSWERS but declines (offline, no path, an unmeasured state) names
    # itself with its reason; a volume never answered at all keeps the
    # membership refusal — the ask could not have come from this endpoint.
        hit = excluded.detect { |volume, _reason| volume.name == asked || volume.volume_path == asked }
        if hit
          raise ForemanHyperv::OperationRefused, format(STORAGE_EXCLUDED_REFUSAL, volume: asked, reason: hit.last)
        end

        raise ForemanHyperv::OperationRefused,
              _('Refusing to place a disk on a shared volume this compute resource has not read from ' \
                'its cluster; nothing was asked of the host with that name')
      end
    end

    # Refuse, before the machine exists, a NIC attach to a
    # switch the chosen owner node cannot deliver. A virtual switch exists per
    # node and the machine attaches by NAME on its owner; a node that
    # lacks the name answers fog's Get-VMSwitch -Name with "No Ethernet switch
    # could be found matching the specified criteria" — measured, and after the
    # machine was already created. The form carries the endpoint list's GUID,
    # so the ask is named back through the endpoint's own listing first: a GUID
    # that listing does not hold escapes name evaluation entirely, and the loud
    # error it earns stays the honest answer (the resolve_nic_switch doctrine,
    # kept verbatim). Every silence passes the create through with fog keeping
    # the last word — no named owner node (a plain API create), a node the map
    # holds nil for, an endpoint list that did not answer: fail-open is one
    # rule everywhere, and nil is never read as absence. It runs wherever
    # validate_placement! runs, so an API update that names computer_name and
    # cluster_name is gated by the same rule (the web edit form never triggers
    # it: its disabled Computer Name select submits no owner), and its
    # house-voice "nothing was created" reads on that path as the literal
    # truth it is — the refusal lands before fog is asked for anything.
    def validate_nic_switches_on_node!(attr)
      computer = attr[:computer_name].presence
      cluster_name = attr[:cluster_name].presence
      return if computer.blank? || cluster_name.blank?

      asked = nested_attributes_for(:interfaces, attr[:interfaces_attributes]).filter_map do |iface|
        compute = iface[:compute_attributes] || iface
        compute[:switch_id].presence
      end
      return if asked.empty?

      _node, present = switch_hosts_map(cluster_name).find { |node, _names| node.to_s.casecmp?(computer.to_s) }
      return if present.nil?

      endpoint = endpoint_switch_list
      return if endpoint.nil?

      asked.each do |guid|
        named = endpoint.detect { |sw| sw[:id].to_s.casecmp?(guid.to_s) }
        next if named.nil?
        next if present.any? { |name| name.to_s.casecmp?(named[:name].to_s) }

        raise ForemanHyperv::OperationRefused,
              format(NIC_SWITCH_NOT_ON_NODE_REFUSAL,
                     switch: named[:name], node: computer,
                     present: present.empty? ? 'no switches at all' : present.join(', '))
      end
    end

    # The node names a machine may be placed on: the configured endpoint, the
    # name the host gives itself, and every node of the cluster it belongs to.
    # Read fresh rather than cached — placement is exactly the decision a stale
    # list gets wrong — and a failed read is a refusal, not an empty set.
    def placement_target_names
      names = []
      begin
        names << URI.parse(url.to_s).host
        names << hypervisor.name
        if (cluster = endpoint_cluster)
          names.concat(cached_cluster_nodes(cluster).map(&:name))
        end
      rescue StandardError => e
    # The fog error's own text can echo the remote command line, so it is
    # logged as its class only and never quoted back to the user.
        logger.warn "Refusing to read placement targets: the membership read answered #{e.class}"
        raise ForemanHyperv::OperationRefused,
              _('Refusing to choose a placement target while the hypervisor could not report its own nodes')
      end
      names.compact.map { |host| host.to_s.downcase }
    end

    # The shared volume a clustered machine's config and disks go on: the one its
    # volumes asked for (the volumes of a machine share one folder, so the first
    # one named wins), or the cluster's first volume when nothing was named. Raising
    # on a volume that is not there — silently placing onto a different one than the
    # user asked for is how machines end up on the wrong storage.
    # Where a clustered machine's config and disks go. made every
    # branch here name itself: an empty placement set says whether the
    # cluster answered no volumes at all or answered volumes it excluded
    # (with each volume's reason), and a named ask that is not placeable
    # distinguishes "this cluster has no such volume" from "it has this one
    # and declined it for a reason" — the operator who typed a real volume
    # name deserves the second answer when it is the truth.
    def placement_storage(cluster, attr)
      return nil unless cluster

      offered, excluded = placement_storage_domains(cluster)
      if offered.empty?
        if excluded.empty?
          raise Foreman::Exception,
                format(_('Cluster %<cluster>s has no shared volumes to place a virtual machine on'),
                       cluster: cluster.name)
        end

        listing = excluded.map { |volume, reason| "#{volume.name} — #{reason}" }.join('; ')
        raise Foreman::Exception,
            format(_('%{cluster} has no placeable shared volume to place a virtual machine on ' \
                     '(excluded: %{excluded})'), cluster: cluster.name, excluded: listing)
      end

    # Presence, not compact — the form's blank option submits '',
    # and an empty instruction hands the choice to placement below, it is
    # not a volume named ''.
      asked = nested_attributes_for(:volumes, attr[:volumes_attributes])
              .map { |vol| vol[:datastore].presence }.compact.first
      return offered.first unless asked

      match = offered.detect { |domain| domain.name == asked || domain.id == asked }
      return match if match

      hit = excluded.detect { |volume, _reason| volume.name == asked || volume.volume_path == asked }
      if hit
        raise Foreman::Exception,
              format(_('%{cluster} has no placeable shared volume named %{volume}: %{reason}'),
                     cluster: cluster.name, volume: asked, reason: hit.last)
      end

      raise Foreman::Exception,
            format(_('Cluster %<cluster>s has no shared volume named %<volume>s'),
                   cluster: cluster.name, volume: asked)
    end

    # ONE read of the cluster's projected volumes answers both questions this
    # era asks: what to OFFER (name/mount-path/size/free-space, ready for the
    # rabl and the form) and what to REFUSE WITH A REASON (each volume that is
    # not placement storage, paired with why). A capacity read that fog itself
    # refuses — a contradicted witness, an uninterpretable answer — travels
    # up untouched: fog already refuses rather than guess, and a rescue here
    # would turn a stated refusal back into silence.
    def placement_storage_domains(cluster)
      return [[], []] unless cluster&.respond_to?(:shared_volumes)

      offered = []
      excluded = []
      cached_shared_volumes(cluster).each do |volume|
        reason = placement_exclusion_reason(volume)
        if reason
          logger.info "Shared volume #{volume.name} of cluster #{cluster.name} is not placement storage: #{reason}"
          excluded << [volume, reason]
          next
        end

        offered << Hyperv::ApiStorageDomain.new(volume.name, volume.volume_path, volume.size, volume.free_space, nil)
      end
      [offered, excluded]
    end

    # The exclusion, decided as ONE pure function so the list, the placement
    # refusals and the membership refusals cannot drift apart on what counts
    # as storage. The online branch still checks the path: a mount path is
    # never synthesised from the volume name, and without one the
    # config path and disk folder would both be guesses.
    def placement_exclusion_reason(volume)
      case volume.state
      when VOLUME_STATE_ONLINE
        return nil if volume.volume_path.to_s.strip.present?

        'it answers no mount path on the node it was read from, and a path is never synthesised from the volume name'
      when VOLUME_STATE_OFFLINE
        'it is offline (cluster resource state 3)'
      when nil
        'it answered no cluster resource state at all'
      else
        "it answers cluster resource state #{volume.state.inspect}, which is neither " \
        'measured Online (2) nor Offline (3)'
      end
    end

    # A machine placed into a cluster is clustered by default; the planned HA
    # checkbox is the way to opt out, and until the form has one, only ha_enabled=0
    # (API and hammer) says so.
    def clusterize?(attr)
      attr[:ha_enabled].to_s != '0'
    end
  end
end
