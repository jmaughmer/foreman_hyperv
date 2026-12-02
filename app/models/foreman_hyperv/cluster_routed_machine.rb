# frozen_string_literal: true

module ForemanHyperv
  # The machine a clustered compute resource answers with when its route
  # cache names the node holding it. Core's PowerManager::Virt constructor
  # dials find_vm_by_uuid inside a hard 15-second Timeout, and no WinRM
  # session this side of the holding node fits that window: the endpoint's
  # Get-VM answers NotFound for machines the cluster owns (measured, WS2025),
  # the role read takes ~16 s and a routed read ~27 s on a fresh shell. The
  # window only wraps the constructor, so the constructor answers with this
  # lazy machine and every real read happens afterwards, uncapped, on the
  # node the cache names. The route is a shortcut, never a claim: a machine
  # that refuses the cached identity is re-read through the cluster role, and
  # only the role's fresh answer may replace the route.
  class ClusterRoutedMachine
    def initialize(compute_resource, uuid, identity)
      @compute_resource = compute_resource
      @uuid = uuid
      @identity = identity
    end

    # A proxy is a machine, never the NotFound the eager read answered.
    def nil?
      false
    end

    def respond_to_missing?(method_name, include_private = false)
      real_vm.respond_to?(method_name, include_private) || super
    end

    # Ruby 3 keeps keywords separate from positional hashes: a *args-only
    # proxy folds vm.teardown(delete_vhd_paths:, underlying:) into one
    # positional Hash, and fog's keywords-only teardown answers ArgumentError
    # (measured: host delete died mid-destroy through a routed machine).
    def method_missing(method_name, *args, **kwargs, &block)
      if real_vm.respond_to?(method_name)
        real_vm.public_send(method_name, *args, **kwargs, &block)
      else
        super
      end
    end

    private

    attr_reader :compute_resource, :uuid, :identity

    def real_vm
      @real_vm ||= routed_read
    end

    def routed_read
      # The identity on the route is the cluster NODE NAME; read_vm_on_node
      # re-resolves how to dial it — override, endpoint, or discovered address.
      compute_resource.read_vm_on_node(uuid, identity)
    rescue Fog::Errors::NotFound, Fog::Hyperv::Errors::PSError, ForemanHyperv::OperationRefused => e
      # The route went stale — the role moved, the node refuses the name it
      # answered before, or the cached node's override or address no longer
      # resolves. One fresh read through the role itself finds a moved owner;
      # with none named, the machine-level error stays the verdict.
      compute_resource.drop_cluster_route(uuid)
      rerouted = compute_resource.read_clustered_vm(uuid)
      raise e unless rerouted

      rerouted
    end
  end
end
