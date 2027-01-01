# frozen_string_literal: true

module ForemanHyperv
  # The SCVMM fabric in one cached read: the configuration for an hour, clusters and capacity
  # for minutes. A failed read is not cached, but remembered in this instance.
  module ScvmmFabric
    # The section groups: the configuration changes rarely (an hour); the
    # membership and capacity change with the fleet (minutes). The resource's
    # own TTL override names both. SLOW + FAST == the fog SECTIONS — the test
    # pins it, so a section fog grows without a group here fails the gate.
    SLOW_SECTIONS = %i[host_groups clouds storage_classifications vm_networks vm_subnets
                       logical_switches port_classifications vm_templates hardware_profiles
                       guest_os_profiles].freeze
    FAST_SECTIONS = %i[server clusters hosts csvs mac_pools ip_pools].freeze

    SCVMM_FABRIC_SLOW_TTL = 1.hour
    SCVMM_FABRIC_FAST_TTL = 5.minutes
    # Past this fraction of a group's TTL the group serves AND refreshes in
    # the background (stale-while-revalidate).
    SCVMM_FABRIC_REVALIDATE_FRACTION = 0.8
    # A failed fabric read memoizes briefly so one page does not re-dial it,
    # then expires so recovery does not need a fresh call or process restart.
    SCVMM_FABRIC_ERROR_TTL = 30

    def scvmm_fabric(fresh: false)
      if !fresh && @scvmm_fabric_error
        raise @scvmm_fabric_error if Time.now.utc.to_f - @scvmm_fabric_error_at.to_f < SCVMM_FABRIC_ERROR_TTL

        @scvmm_fabric_error = nil
        @scvmm_fabric_error_at = nil
      end
      return @scvmm_fabric if !fresh && @scvmm_fabric

      begin
        fabric = scvmm_fabric_read(fresh: fresh)
      rescue StandardError => e
        @scvmm_fabric_error = e
        @scvmm_fabric_error_at = Time.now.utc.to_f
        raise
      end
      @scvmm_fabric = fabric
      @scvmm_fabric_error = nil
      @scvmm_fabric_error_at = nil
      fabric
    end

    # One section of the cached fabric. A section the answer omits decodes to
    # its empty shape (fog's slice_fabric), never a crash — and the decode
    # names itself in the log: a silent empty answering for a section the
    # answer never carried masks a fabric mismatch downstream.
    def scvmm_fabric_section(section)
      scvmm_fabric_group(FAST_SECTIONS.include?(section) ? :fast : :slow).fetch(section) do
        logger.warn "Hyperv #{name}: the SCVMM fabric answer named no #{section} section; " \
                    'it decoded to the empty default'
        section == :server ? {} : []
      end
    end

    def scvmm_server
      scvmm_fabric_section(:server)
    end

    def scvmm_clusters
      scvmm_fabric_section(:clusters)
    end

    def scvmm_hosts
      scvmm_fabric_section(:hosts)
    end

    def scvmm_host_groups
      scvmm_fabric_section(:host_groups)
    end

    def scvmm_clouds
      scvmm_fabric_section(:clouds)
    end

    def scvmm_storage_classifications
      scvmm_fabric_section(:storage_classifications)
    end

    def scvmm_csvs
      scvmm_fabric_section(:csvs)
    end

    def scvmm_vm_networks
      scvmm_fabric_section(:vm_networks)
    end

    def scvmm_vm_subnets
      scvmm_fabric_section(:vm_subnets)
    end

    def scvmm_logical_switches
      scvmm_fabric_section(:logical_switches)
    end

    def scvmm_port_classifications
      scvmm_fabric_section(:port_classifications)
    end

    def scvmm_mac_pools
      scvmm_fabric_section(:mac_pools)
    end

    def scvmm_ip_pools
      scvmm_fabric_section(:ip_pools)
    end

    def scvmm_vm_templates
      scvmm_fabric_section(:vm_templates)
    end

    def scvmm_hardware_profiles
      scvmm_fabric_section(:hardware_profiles)
    end

    def scvmm_guest_os_profiles
      scvmm_fabric_section(:guest_os_profiles)
    end

    # A warm fabric proves the connection: a cached group answers the probe
    # without a dial. Cold (or failed) answers false — the probe dials.
    def scvmm_fabric_warm?
      return true if @scvmm_fabric

      !scvmm_fabric_group_read(:fast).nil? || !scvmm_fabric_group_read(:slow).nil?
    end

    # The host of the machine from the cached fabric, with its cluster. nil when the fabric does
    # not know it.
    def scvmm_host_row_for_vm(vm)
      host_name = vm.computer_name.to_s
      return nil if host_name.empty?

      ForemanHyperv::ScvmmNodeDirectory.host_row(scvmm_hosts, host_name)
    rescue StandardError
      nil
    end

    # The name of the cluster of a host, or nil.
    def scvmm_cluster_name_for_host(host)
      return nil if host.nil?

      cluster_id = host[:host_cluster_id].to_s
      return nil if cluster_id.empty?

      scvmm_clusters_by_id[cluster_id.downcase]&.fetch(:name, nil).presence
    rescue StandardError
      nil
    end

    # The name of the machine's cluster from the cached fabric, or nil when its host is unknown.
    def scvmm_cluster_name_for_vm(vm)
      scvmm_cluster_name_for_host(scvmm_host_row_for_vm(vm))
    end

    # Reads the group again in the background. Nothing is stored when the cache was cleared in the
    # meantime. Public, because the background job calls it.
    def scvmm_fabric_revalidate(group, pinned_scope)
      cache = scvmm_fabric_cache(group)
      return if cache.cache_scope != pinned_scope

      data = client.get_scvmm_fabric(sections: scvmm_fabric_sections(group))
      scvmm_fabric_write(group, data, scope: pinned_scope)
    end

    # One group for a typed section read; the whole-fabric readers keep their own merge path.
    def scvmm_fabric_group(group)
      @scvmm_fabric_groups ||= {}
      return @scvmm_fabric_groups[group] if @scvmm_fabric_groups.key?(group)

      entry = scvmm_fabric_group_read(group)
      @scvmm_fabric_groups[group] = if entry
                                      entry.fetch(:data)
                                    else
                                      client.get_scvmm_fabric(sections: scvmm_fabric_sections(group))
                                    end
    end

    # The deprecated route searches the fabric's unscoped storage domains.
    def scvmm_storage_domain(name)
      scvmm_available_storage_domains(nil).detect do |domain|
        domain.id == name || domain.name == name
      end
    end

    private

    def scvmm_clusters_by_id
      @scvmm_clusters_by_id ||= scvmm_clusters.index_by { |cluster| cluster[:id].to_s.downcase }
    end

    # The read path: both groups cached — serve the merge and revalidate what
    # aged; one group cold — read that group's sections live once; both cold —
    # ONE unfiltered read writes both keys (the cold path pays one shell).
    def scvmm_fabric_read(fresh:)
      return scvmm_fabric_full_read if fresh

      slow = scvmm_fabric_group_read(:slow)
      fast = scvmm_fabric_group_read(:fast)
      return scvmm_fabric_full_read if slow.nil? && fast.nil?

      if slow.nil? || fast.nil?
        group = slow.nil? ? :slow : :fast
        data = client.get_scvmm_fabric(sections: scvmm_fabric_sections(group))
        scvmm_fabric_write(group, data)
        return scvmm_fabric_merge(slow&.fetch(:data), fast&.fetch(:data), data)
      end

      scvmm_fabric_revalidate_when_aged(:slow, slow)
      scvmm_fabric_revalidate_when_aged(:fast, fast)
      scvmm_fabric_merge(fast[:data], slow[:data])
    end

    def scvmm_fabric_full_read
      data = client.get_scvmm_fabric
      scvmm_fabric_write(:slow, data)
      scvmm_fabric_write(:fast, data)
      data
    end

    def scvmm_fabric_merge(*parts)
      parts.reduce({}) { |merged, part| merged.merge(part || {}) }
    end

    def scvmm_fabric_write(group, data, scope: nil)
      payload = (data || {}).slice(*scvmm_fabric_sections(group))
      return if payload.empty?

      scvmm_fabric_cache(group).write(scvmm_fabric_group_key(group),
                                      { fetched_at: Time.now.utc.to_f,
                                        scope: scope || scvmm_fabric_cache(group).cache_scope,
                                        data: payload })
    end

    def scvmm_fabric_group_read(group)
      entry = scvmm_fabric_cache(group).read(scvmm_fabric_group_key(group))
      return nil unless entry.is_a?(Hash) && entry[:data].is_a?(Hash)

      entry
    end

    # Past 80% of the TTL the group serves AND refreshes behind the scene.
    # The scope pins on the foreground thread BEFORE dispatch; the writer
    # re-checks it, so an in-flight refresh never overwrites a user-triggered
    # Refresh Cache (which rolls the scope).
    def scvmm_fabric_revalidate_when_aged(group, entry)
      ttl = scvmm_fabric_ttl(group)
      return if Time.now.utc.to_f - entry[:fetched_at].to_f < ttl * SCVMM_FABRIC_REVALIDATE_FRACTION

      pinned = scvmm_fabric_cache(group).cache_scope
      ForemanHyperv::BackgroundRead.start(scvmm_fabric_lock_key(group), id) do |resource|
        resource.scvmm_fabric_revalidate(group, pinned)
      end
    end

    def scvmm_fabric_ttl(group)
      override = hyperv_cache_ttl_seconds
      return override.to_f if override

      (group == :slow ? SCVMM_FABRIC_SLOW_TTL : SCVMM_FABRIC_FAST_TTL).to_f
    end

    def scvmm_fabric_cache(group)
      @scvmm_fabric_caches ||= {}
      @scvmm_fabric_caches[group] ||= ForemanHyperv::ShortLivedCache.new(
        self, entry_duration: scvmm_fabric_ttl(group).seconds
      )
    end

    def scvmm_fabric_sections(group)
      group == :slow ? SLOW_SECTIONS : FAST_SECTIONS
    end

    def scvmm_fabric_group_key(group)
      "fabric-#{group}-#{connection_fingerprint}"
    end

    def scvmm_fabric_lock_key(group)
      "#{ForemanHyperv::BackgroundRead::LOCK_PREFIX}/scvmm-fabric-#{group}/#{id}"
    end

    # A row by its id or its name.
    def scvmm_find(rows, ref)
      wanted = ref.to_s.downcase
      rows.find { |row| row[:id].to_s.downcase == wanted || row[:name].to_s.downcase == wanted }
    end

    def scvmm_ids(list)
      Array(list).map { |id| id.to_s.downcase }
    end

    # The hosts this request or the cache already has. Never asks the server.
    def loaded_scvmm_hosts
      memory = @scvmm_fabric[:hosts] if @scvmm_fabric.is_a?(Hash)
      return memory if memory.is_a?(Array)

      Array(scvmm_fabric_group_read(:fast)&.dig(:data, :hosts))
    end

    # Finds a row in the cached fabric. A GUID that is missing is read again, once per create,
    # because it may be new; then it is refused.
    def scvmm_find_fabric(rows, section, ref)
      found = scvmm_find(rows, ref)
      return found if found || @scvmm_fabric_reread.nil? || @scvmm_fabric_reread.key?(section)
      return found unless Fog::Hyperv::GUID_SHAPE.match?(ref.to_s.strip)

      @scvmm_fabric_reread[section] = true
      data = begin
        client.get_scvmm_fabric(sections: [section])[section]
      rescue StandardError
        nil
      end
      data && scvmm_find(data, ref)
    end

    # The CSV's derived storage root: the canonical mount form a CSV name
    # carries. A CSV whose name the canonical form cannot carry names no root:
    # it drops — and WARNS, naming itself with the reason (the silent drop was
    # the trap). Every fabric read shares this one derivation.
    def scvmm_csv_root(csv)
      csv_name = csv[:name].to_s.strip
      return scvmm_dropped_csv_root(csv_name, 'empty') if csv_name.empty? || csv_name == '.'
      return scvmm_dropped_csv_root(csv_name, 'traversal') if csv_name.include?('..')

      if csv_name.match?(/\A[A-Za-z]:\\/)
        csv_name
      elsif csv_name.match?(/\A[A-Za-z0-9._\- ]+\z/)
        "C:\\ClusterStorage\\#{csv_name}"
      else
        scvmm_dropped_csv_root(csv_name, 'shape')
      end
    end

    # The drop's self-naming — an operator-facing log line, not localized (the
    # section decode's own idiom): the name + the reason, every time.
    def scvmm_dropped_csv_root(csv_name, reason)
      logger.warn "Hyperv #{name}: the SCVMM fabric named a CSV root the gate dropped (#{reason}): " \
                  "#{csv_name.inspect} — it names no storage root"
      nil
    end

    def scvmm_available_clusters
      hosts_by_cluster = scvmm_hosts.each_with_object(Hash.new(0)) do |host, counts|
        counts[host[:host_cluster_id].to_s] += 1
      end
      scvmm_clusters.map do |cluster|
        count = hosts_by_cluster[cluster[:id].to_s]
        ClusterInventory::ApiCluster.new(cluster[:name], cluster[:id], nil, nil, count)
      end
    rescue StandardError => e
      Rails.logger.warn "The SCVMM cluster listing for #{name} could not be read: #{e.class}"
      []
    end

    def scvmm_available_networks(cluster_id = nil)
      networks = scvmm_vm_networks
      if cluster_id.present?
        cluster = scvmm_find(scvmm_clusters, cluster_id)
        if cluster
          scope = scvmm_network_scope(cluster)
          networks = networks.select { |network| scvmm_network_in_scope?(network, scope) }
        end
      end
      networks.map do |network|
        SwitchListing::ApiNetwork.new(network[:name], network[:id], nil, nil, nil)
      end
    rescue StandardError => e
      Rails.logger.warn "The SCVMM network listing for #{name} could not be read: #{e.class}"
      []
    end

    def scvmm_network_scope(cluster)
      group_ids = scvmm_hosts.select { |host| host[:host_cluster_id].to_s == cluster[:id].to_s }
                             .map { |host| host[:host_group_id].to_s.downcase }
      Set.new(group_ids + [cluster[:id].to_s.downcase, cluster[:name].to_s.downcase])
    end

    def scvmm_network_in_scope?(network, scope)
      ids = scvmm_ids([network[:cluster_id], network[:cluster_name], network[:host_group_id],
                       *Array(network[:host_group_ids])]).reject(&:empty?)
      return true if ids.empty?

      ids.any? { |id| scope.include?(id) }
    end

    def scvmm_available_storage_domains(cluster_id = nil)
      if cluster_id.blank?
        return scvmm_storage_classifications.map do |classification|
          Hyperv::ApiStorageDomain.new(classification[:name], classification[:id],
                                       classification[:capacity], classification[:free_space], nil)
        end
      end

      cluster = scvmm_clusters.find do |c|
        c[:id].to_s == cluster_id.to_s || c[:name].to_s == cluster_id.to_s
      end
      return [] if cluster.nil?

      cluster_name = cluster[:name].to_s
      scvmm_csvs.select { |csv| csv[:cluster_name].to_s == cluster_name }
                .filter_map do |csv|
                  root = scvmm_csv_root(csv)
                  next if root.nil?

                  Hyperv::ApiStorageDomain.new(csv[:name], root, csv[:capacity], csv[:free_space], nil)
                end
    rescue StandardError => e
      Rails.logger.warn "The SCVMM storage domains for #{name} could not be read: #{e.class}"
      []
    end
  end
end
