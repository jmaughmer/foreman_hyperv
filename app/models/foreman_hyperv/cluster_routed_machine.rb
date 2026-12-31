# frozen_string_literal: true

module ForemanHyperv
  # The machine when the cache names its node. Core reads a machine inside a 15 second limit,
  # which a WinRM session can exceed, so the read happens on first use. When the machine has
  # moved it is read through the cluster role, which also corrects the cache.
  class ClusterRoutedMachine < LazyMachineProxy
    def initialize(compute_resource, uuid, node)
      super(compute_resource, uuid)
      @node = node
    end

    private

    attr_reader :node

    # The route names the cluster NODE; the resource re-resolves at dial time
    # how to reach it and re-reads through the role once if the route is stale.
    def perform_read
      compute_resource.read_routed_vm(uuid, node)
    end
  end
end
