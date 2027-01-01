# frozen_string_literal: true

module ForemanHyperv
  # Cluster-backed instance listing through the verdict-gated pipeline; stand-alone uses fog directly.
  module Listing
    # Cluster inventory fans out per owner because Get-VM sees only the local node.
    def direct_vms(attrs = {})
      started = instance_variable_defined?(:@listing_pipeline) || cached_cluster_verdict == false
      launch_listing_pipeline unless started

      return client.servers(attrs) unless cluster_endpoint?

      ClusterNodeServers.new(self, pipeline: @listing_pipeline)
    end

    protected

    # Start slow reads early; machines and roles load only when requested.
    def launch_listing_pipeline
      @listing_pipeline = ListingPipeline.start(self, verdict: cached_cluster_verdict) do |roles_client|
        pipelined_role_read(roles_client)
      end
    end

    # Each lane answers once; nil asks the live path.
    def consumed_endpoint_probe
      take_lane('cluster probe', 'asking the endpoint directly', &:endpoint_probe)
    end

    def take_pipelined_role_read
      take_lane('cluster role read', 'reading cluster roles synchronously', &:role_read)
    end

    def take_lane(lane, fallback)
      return nil unless @listing_pipeline

      ForemanHyperv::LaneTake.take(name, lane, fallback) { yield @listing_pipeline }
    end

    # The read's node; a stand-alone machine owns itself.
    def reading_node(vm)
      vm.computer_name
    end
  end
end
