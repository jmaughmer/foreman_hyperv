# frozen_string_literal: true

module ForemanHyperv
  # Enumerable compatibility adapter for the machine listing returned by core.
  class ClusterNodeServers
    include Enumerable

    MAX_CONCURRENT_NODE_READS = ListingPipeline::MAX_CONCURRENT_NODE_READS

    def initialize(compute_resource, pipeline: nil)
      @cr = compute_resource
      @pipeline = pipeline
      @reads = {}
      @dropped_by_filter = {}
    end

    def all(filters = {})
      key = filters.is_a?(Hash) ? filters.dup.freeze : filters
      if @reads.key?(key)
        @cr.unreachable_cluster_computers = @dropped_by_filter[key]
        return @reads[key]
      end

      listing = if @pipeline
                  @pipeline.machines(filters) { |build| @machine_listing ||= build.call }
                else
                  (@machine_listing ||= ListingPipeline.build_machine_listing(@cr)).call(filters)
                end
      @dropped_by_filter[key] = listing.dropped_nodes
      @cr.unreachable_cluster_computers = listing.dropped_nodes
      @reads[key] = listing.rows
    end

    def each(&block)
      return enum_for(:each) unless block

      all.each(&block)
      self
    end
  end
end
