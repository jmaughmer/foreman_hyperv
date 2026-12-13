# frozen_string_literal: true

module ForemanHyperv
  # The lazy machine both deferred answers share: the machine's own identity
  # answers from the route or the claim without a dial, and every other read
  # passes to the real fog model the first time anything asks for it.
  class LazyMachineProxy
    def initialize(compute_resource, uuid)
      @compute_resource = compute_resource
      @uuid = uuid
    end

    # The machine's own identity answers without a dial: callers comparing
    # vm.id or vm.identity must never pay a WinRM read.
    def id
      @uuid
    end
    alias identity id

    # Capability checks answer from the model class, never from a read:
    # respond_to? — and the present?/blank? built on it — must not dial the
    # machine the proxy stands in for. The plugin's fog extensions ride the
    # Server class's own ancestor chain (the engine prepends them), so their
    # methods count too.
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

    # Each proxy decides how the real read reaches the machine.
    def perform_read
      raise NotImplementedError
    end
  end
end
