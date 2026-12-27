# frozen_string_literal: true

module ForemanHyperv
  # The instance list: on a cluster it is the cluster's inventory, started
  # through the listing pipeline the verdict gates; on a stand-alone it is
  # the bare fog collection.
  module Listing
    extend ActiveSupport::Concern

    # On a cluster the instance list is the cluster's inventory: Get-VM answers
    # only for the node it ran on, so the listing gets the same per-owner reach
    # actions use, with speculative reads overlapped on their own clients.
    def direct_vms(attrs = {})
      started = instance_variable_defined?(:@listing_pipeline) || cached_cluster_verdict == false
      launch_listing_pipeline unless started

      return client.servers(attrs) unless cluster_endpoint?

      ClusterNodeServers.new(self, pipeline: @listing_pipeline)
    end

    protected

    # Starts the slow reads of the list early. A known cluster reads its nodes at once;
    # otherwise the cluster probe runs first. Machines and roles are read only when asked for.
    def launch_listing_pipeline
      @listing_pipeline = ListingPipeline.start(self, verdict: cached_cluster_verdict) do |roles_client|
        pipelined_role_read(roles_client)
      end
    end

    # Each lane answers once. nil means "ask live": there is no pipeline, its answer was taken
    # already, or the lane failed.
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

    # The node the read ran through (vm.computer_name); for a stand-alone
    # machine that is the owner itself.
    def reading_node(vm)
      vm.computer_name
    end
  end
end
