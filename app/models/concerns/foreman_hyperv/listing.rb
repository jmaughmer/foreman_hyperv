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
    def vms(attrs = {})
      started = instance_variable_defined?(:@listing_pipeline) || cached_cluster_verdict == false
      launch_listing_pipeline unless started

      return client.servers(attrs) unless cluster_endpoint?

      ClusterNodeServers.new(self, pipeline: @listing_pipeline)
    end

    protected

    # Start the speculative endpoint-side reads once per resource instance.
    # The verdict the page already holds decides what starts: a known cluster
    # starts the node read at t=0, a cold start chains it behind the probe's
    # CLUSTER answer. The rows hop is lazy inside the pipeline (a filtered
    # listing never walks it) and the role listing rides the lane on demand.
    def launch_listing_pipeline
      @listing_pipeline = ListingPipeline.start(self, verdict: cached_cluster_verdict) do |roles_client|
        pipelined_role_read(roles_client)
      end
    end

    # The node the read ran through (vm.computer_name); for a stand-alone
    # machine that is the owner itself.
    def reading_node(vm)
      vm.computer_name
    end
  end
end
