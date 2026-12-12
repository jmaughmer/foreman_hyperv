# frozen_string_literal: true

module ForemanHyperv
  # The SCVMM fabric: the batched read cached behind the connection
  # fingerprint, the typed readers over its 15 sections, and the placement
  # listings (clusters, networks, storage domains) that answer from it. A
  # failed read is never cached — the next call re-reads rather than serving a
  # poisoned key. Included last, so these overrides win over ClusterInventory
  # and SwitchListing.
  module ScvmmFabric
    extend ActiveSupport::Concern

    # The fabric's own inventory TTL: the same five minutes the cluster cache
    # rides, unless the resource names its own.
    SCVMM_FABRIC_CACHE_EXPIRY = 5.minutes

    # The batched read, cached: one shell cold, zero warm. `fresh: true` reads
    # live (an explicit test never rides a warm cache); a read that raises
    # writes nothing, so the next call re-reads.
    def scvmm_fabric(fresh: false)
      key = scvmm_fabric_cache_key
      unless fresh
        cached = scvmm_fabric_cache.read(key) if scvmm_fabric_cache.cache_enabled?
        return cached if cached
      end

      fabric = client.get_scvmm_fabric
      scvmm_fabric_cache.write(key, fabric) if scvmm_fabric_cache.cache_enabled?
      fabric
    end

    # One section of the cached fabric. A section the answer omits decodes to
    # its empty shape (fog's slice_fabric), never a crash — and the decode
    # names itself in the log: a silent empty answering for a section the
    # answer never carried masks a fabric mismatch downstream.
    def scvmm_fabric_section(section)
      scvmm_fabric.fetch(section) do
        logger.warn "Hyperv #{name}: the SCVMM fabric answer named no #{section} section; " \
                    'it decoded to the empty default'
        section == :server ? {} : []
      end
    end

    # The typed readers, one per contract section.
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

    # The placement listings answer from the fabric. Direct mode answers super
    # UNRESCUED — the direct path's own refusals must travel up untouched (the
    # disk form's sweep warns on them); only the SCVMM arm fails open, an empty
    # listing rather than a placement guess, when the fabric read fails.
    def available_clusters
      return super unless scvmm_management?

      scvmm_available_clusters
    end

    # SCVMM networks are the fabric's VM networks; cloud/host-group scoping of
    # them is a lifecycle concern (Phase 4), so the read-only answer is the
    # whole fabric's set.
    def available_networks(_cluster_id = nil)
      return super unless scvmm_management?

      scvmm_available_networks
    end

    # The id round-trip (core passes the ids available_clusters emitted into
    # here): resolve the cluster by id OR name, then answer its CSVs. The id
    # a storage domain carries is the DERIVED storage root (D-P5-1 — the
    # canonical CSV mount form), so a form pick validates against the roots
    # the bootdisk seam answers.
    def available_storage_domains(cluster_id = nil)
      return super unless scvmm_management?

      scvmm_available_storage_domains(cluster_id)
    end

    private

    def scvmm_available_clusters
      hosts = scvmm_hosts
      scvmm_clusters.map do |cluster|
        count = hosts.count { |host| host[:host_cluster_id].to_s == cluster[:id].to_s }
        ClusterInventory::ApiCluster.new(cluster[:name], cluster[:id], nil, nil, count)
      end
    rescue StandardError => e
      Rails.logger.warn "The SCVMM cluster listing for #{name} could not be read: #{e.class}"
      []
    end

    def scvmm_available_networks
      scvmm_vm_networks.map do |network|
        SwitchListing::ApiNetwork.new(network[:name], network[:id], nil, nil, nil)
      end
    rescue StandardError => e
      Rails.logger.warn "The SCVMM network listing for #{name} could not be read: #{e.class}"
      []
    end

    def scvmm_available_storage_domains(cluster_id)
      return [] if cluster_id.blank?

      cluster = scvmm_clusters.find do |c|
        c[:id].to_s == cluster_id.to_s || c[:name].to_s == cluster_id.to_s
      end
      return [] if cluster.nil?

      cluster_name = cluster[:name].to_s
      scvmm_csvs.select { |csv| csv[:cluster_name].to_s == cluster_name }
                .filter_map do |csv|
                  # A CSV whose name the canonical form cannot carry names no
                  # root: it is dropped, never offered as a placement.
                  root = scvmm_csv_root(csv)
                  next if root.nil?

                  Hyperv::ApiStorageDomain.new(csv[:name], root, csv[:capacity], csv[:free_space], nil)
                end
    rescue StandardError => e
      Rails.logger.warn "The SCVMM storage domains for #{name} could not be read: #{e.class}"
      []
    end

    # The key rides the fingerprint (which now carries mode/server/port), so
    # any connection edit — including a mode switch — reads live.
    def scvmm_fabric_cache_key
      :"scvmm-fabric-#{connection_fingerprint}"
    end

    def scvmm_fabric_cache
      ttl = hyperv_cache_ttl_seconds
      @scvmm_fabric_cache ||= ForemanHyperv::ShortLivedCache.new(
        self,
        entry_duration: ttl ? ttl.seconds : SCVMM_FABRIC_CACHE_EXPIRY
      )
    end
  end
end
