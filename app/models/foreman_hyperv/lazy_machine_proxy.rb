# frozen_string_literal: true

module ForemanHyperv
  # Deferred machine proxy: identity answers locally; other reads load the fog model.
  class LazyMachineProxy
    def initialize(compute_resource, uuid)
      @compute_resource = compute_resource
      @uuid = uuid
    end

    # Identity stays local so callers comparing vm.id never dial.
    def id
      @uuid
    end
    alias identity id

    def respond_to_missing?(method_name, include_private = false)
      Fog::Hyperv::Compute::Server.public_method_defined?(method_name) || super
    end

    # Ruby 3 keeps keywords separate from positional hashes: a *args-only
    # proxy folds vm.teardown(delete_vhd_paths:, underlying:,
    # remove_cluster_role:) into one positional Hash, and fog's
    # keywords-only teardown answers ArgumentError.
    def method_missing(method_name, ...)
      if real_vm.respond_to?(method_name)
        real_vm.public_send(method_name, ...)
      else
        super
      end
    end

    private

    attr_reader :compute_resource, :uuid

    def real_vm
      @real_vm ||= perform_read
    end

    def perform_read
      raise NotImplementedError
    end
  end
end
