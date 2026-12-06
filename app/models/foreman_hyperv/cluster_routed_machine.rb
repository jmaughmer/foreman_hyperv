# frozen_string_literal: true

module ForemanHyperv
  # The machine a clustered compute resource answers with when its route
  # cache names the node holding it. Core's PowerManager::Virt constructor
  # dials find_vm_by_uuid inside a hard 15-second Timeout, and no WinRM
  # session this side of the holding node fits that window. The window only
  # wraps the constructor, so the constructor answers with this lazy machine
  # and every real read happens afterwards, uncapped, on the node the cache
  # names. The route is a shortcut, never a claim: a machine that refuses the
  # cached node is re-read through the cluster role, and only the role's
  # fresh answer may replace the route.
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
