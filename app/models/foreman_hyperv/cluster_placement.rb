# frozen_string_literal: true

module ForemanHyperv
  # Where a machine may be placed, checked against what the hypervisor named.
  # computer_name must be a host the endpoint reported or a node on the cluster's
  # unfiltered node list; cluster_name must be in the cached cluster listing; a
  # volume must be one of that cluster's shared volumes AND placeable storage.
  # Every membership test is answered by a read the user's string never enters.
  module ClusterPlacement
    VOLUME_STATE_ONLINE = 2
    VOLUME_STATE_OFFLINE = 3

    # A volume the cluster answers but does not offer gets its exclusion named.
    STORAGE_EXCLUDED_REFUSAL =
      N_('Refusing to place a disk on the shared volume %<volume>s: %<reason>s. ' \
         'It is a volume of this cluster but not placement storage; nothing was ' \
         'asked of the host.')
    # The chosen storage answering no mount path: neither a guessed path nor a relative disk folder.
    STORAGE_BLANK_PATH_REFUSAL =
      N_('Refusing to place the virtual machine on the shared volume ' \
         '%<volume>s: the volume answers no mount path, and no config path ' \
         'or disk folder may be guessed from its name — a guessed path lands ' \
         'the files on one node’s local disk, off the cluster. Nothing was ' \
         'asked of the host and nothing was created.')
    # A switch the owning node cannot deliver, refused before the machine exists.
    NIC_SWITCH_NOT_ON_NODE_REFUSAL =
      N_('Refusing to attach the virtual machine to the switch %<switch>s: ' \
         'the node %<node>s answers a completed switch read that does not ' \
         'include it (that node answers: %<present>s). Nothing was asked of ' \
         'the host and nothing was created.')

    # The disk form's shared-volume sweep, once per request: the form renders
    # a row per volume (and the Add Volume template), and every row would
    # otherwise rebuild the same offered list and re-log the same
    # excluded-volume lines. A read that fails answers no domains and warns
    # once per request — never a 500 mid-form. The VM form's disk partial
    # reads this at render time, so it is the resource's public surface.
    def form_storage_domains(cluster)
      @form_storage_domains ||= {}
      key = cluster.name.to_s
      return @form_storage_domains[key] if @form_storage_domains.key?(key)

      begin
        @form_storage_domains[key] = available_storage_domains(cluster.name)
      rescue StandardError => e
        logger.warn "Hyper-V shared volumes for #{cluster.name} could not be read for the disk form: " \
                    "#{e.message.lines.first}"
        @form_storage_domains[key] = []
      end
    end

    private

    # Fail closed: a membership read that does not answer refuses the operation.
    def validate_placement!(attr)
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

      validate_nic_switches_on_node!(attr)

      asked_volumes = nested_attributes_for(:volumes, attr[:volumes_attributes])
                      .reject { |vol| vol[:_delete] == '1' || vol[:_destroy] == '1' }
                      .filter_map { |vol| vol[:datastore].presence }
      return if asked_volumes.empty?

      cluster = cluster_name ? cluster_named(cluster_name) : endpoint_cluster
      offered, excluded = placement_storage_domains(cluster)
      asked_volumes.each do |asked|
        next if offered.any? { |domain| domain.name == asked || domain.id == asked }

        hit = excluded.detect { |volume, _reason| volume.name == asked || volume.volume_path == asked }
        if hit
          raise ForemanHyperv::OperationRefused.new(STORAGE_EXCLUDED_REFUSAL,
                                                    volume: sanitize_text(asked), reason: sanitize_text(hit.last))
        end

        raise ForemanHyperv::OperationRefused,
              _('Refusing to place a disk on a shared volume this compute resource has not read from ' \
                'its cluster; nothing was asked of the host with that name')
      end
    end

    def validate_nic_switches_on_node!(attr)
      computer = attr[:computer_name].presence
      # A create that names no cluster is the endpoint's own machine: the
      # endpoint IS the node this check reads (validate_placement! resolves
      # the cluster the same way).
      cluster_name = attr[:cluster_name].presence || endpoint_cluster&.name
      return if computer.blank? || cluster_name.blank?

      asked = nested_attributes_for(:interfaces, attr[:interfaces_attributes])
              .reject { |iface| iface[:_destroy] == '1' || iface[:_delete] == '1' }
              .filter_map do |iface|
                compute = iface[:compute_attributes] || iface
                { id: compute[:switch_id].presence, name: compute[:switch_name].presence }.presence
              end
      return if asked.empty?

      _node, present = switch_hosts_map(cluster_name).find { |node, _names| node.to_s.casecmp?(computer.to_s) }
      return if present.nil?

      endpoint = endpoint_switch_list
      return if endpoint.nil?

      asked.each do |switch|
        # A GUID is translated through the endpoint's list first; a name is
        # the node's own vocabulary already. A switch neither list holds
        # escapes evaluation — the loud fog error stays its honest answer.
        named = switch[:name] || endpoint.detect { |sw| sw[:id].to_s.casecmp?(switch[:id].to_s) }&.fetch(:name)
        next if named.nil?
        next if present.any? { |name| name.to_s.casecmp?(named.to_s) }

        present_list = present.empty? ? 'no switches at all' : present.join(', ')
        raise ForemanHyperv::OperationRefused.new(NIC_SWITCH_NOT_ON_NODE_REFUSAL,
                                                  switch: sanitize_text(named), node: sanitize_text(computer),
                                                  present: sanitize_text(present_list))
      end
    end

    # Fails closed: an unreadable membership source refuses rather than answering empty.
    def placement_target_names
      names = []
      begin
        names << URI.parse(url.to_s).host
        names << hypervisor.name
        if (cluster = endpoint_cluster)
          names.concat(cached_cluster_nodes(cluster).map(&:name))
        end
      rescue StandardError => e
        logger.warn "Refusing to read placement targets: the membership read answered #{e.class}"
        raise ForemanHyperv::OperationRefused,
              _('Refusing to choose a placement target while the hypervisor could not report its own nodes')
      end
      names.compact.map { |host| host.to_s.downcase }
    end

    def placement_storage(cluster, attr)
      return nil unless cluster

      offered, excluded = placement_storage_domains(cluster)
      if offered.empty?
        if excluded.empty?
          raise Foreman::Exception.new(_('Cluster %<cluster>s has no shared volumes to place a virtual machine on'),
                                       cluster: sanitize_text(cluster.name))
        end

        listing = excluded.map { |vol, reason| "#{sanitize_text(vol.name)} — #{sanitize_text(reason)}" }.join('; ')
        raise Foreman::Exception.new(
          _('%{cluster} has no placeable shared volume to place a virtual machine on (excluded: %{excluded})'),
          cluster: sanitize_text(cluster.name), excluded: listing
        )
      end

      asked = nested_attributes_for(:volumes, attr[:volumes_attributes])
              .map { |vol| vol[:datastore].presence }.compact.first
      return offered.first unless asked

      placement_domain(cluster, offered, excluded, asked)
    end

    # One asked name resolves to its offered domain, or refuses with the
    # exclusion named.
    def placement_domain(cluster, offered, excluded, asked)
      match = offered.detect { |domain| domain.name == asked || domain.id == asked }
      return match if match

      hit = excluded.detect { |volume, _reason| volume.name == asked || volume.volume_path == asked }
      if hit
        raise Foreman::Exception.new(_('%{cluster} has no placeable shared volume named %{volume}: %{reason}'),
                                     cluster: sanitize_text(cluster.name), volume: sanitize_text(asked),
                                     reason: sanitize_text(hit.last))
      end

      raise Foreman::Exception.new(_('Cluster %<cluster>s has no shared volume named %<volume>s'),
                                   cluster: sanitize_text(cluster.name), volume: sanitize_text(asked))
    end

    # The cluster a submission's disks place against — the resolution
    # validate_placement! gates on, so the builders and the gate agree.
    def placement_cluster(attr)
      cluster_name = attr[:cluster_name].presence
      cluster_name ? cluster_named(cluster_name) : endpoint_cluster
    end

    # One row's chosen shared volume, resolved to its domain; a row that
    # names nothing places where the machine places. The gate has already
    # refused what the cluster does not offer, so a name the cache no longer
    # offers is a read that flapped between the two — the disk refuses rather
    # than landing on the wrong CSV.
    def volume_storage(attr, volume)
      asked = volume[:datastore].presence
      return nil if asked.nil?

      cluster = placement_cluster(attr)
      return nil if cluster.nil?

      offered, excluded = placement_storage_domains(cluster)
      domain = placement_domain(cluster, offered, excluded, asked)
      # A chosen storage with no mount path refuses outright, exactly like
      # the machine-level placement refuses it.
      if domain.id.to_s.strip.empty?
        raise ForemanHyperv::OperationRefused.new(STORAGE_BLANK_PATH_REFUSAL, volume: sanitize_text(domain.name))
      end

      domain
    end

    def placement_storage_domains(cluster)
      # An identifier that names no cluster answers "no domains", not a crash:
      # a nil cluster has no volumes to sweep. Memoized per instance: one
      # request sweeps the cluster's volumes once, however many forms ask.
      return [[], []] if cluster.nil?

      @placement_storage_domains ||= {}
      key = cluster.name.to_s
      @placement_storage_domains[key] ||= classify_placement_storage_domains(cluster)
    end

    def classify_placement_storage_domains(cluster)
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
        'Online (2) nor Offline (3)'
      end
    end

    # The create form never posts ha_enabled (no checkbox exists), so absent
    # or blank means clustered. A named flag opts out on any false spelling —
    # the JSON API sends real booleans and strings, hammer sends "false"/"0".
    def clusterize?(attr)
      raw = attr[:ha_enabled]
      return true if raw.nil? || raw.to_s.strip.empty?

      Foreman::Cast.to_bool(raw)
    end
  end
end
