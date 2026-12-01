# frozen_string_literal: true

module ForemanHyperv
  # The machine a boot disk ride answers with while its claim is live. Core's
  # PowerManager::Virt constructor dials find_vm_by_uuid inside a hard
  # 15-second Timeout before any provider hook runs, and one WinRM round trip
  # on a satellite link exceeds that budget every time (measured 15.2 s): the
  # power request died as "Timeout has occurred while communicating with ..."
  # before the deferring start_vm could mark the ride, stranding the machine
  # attached but powered off forever. The ride knows this machine's power
  # state without asking the node: it created the machine off, its attach
  # gate refuses anything but off, and the only start during the ride is the
  # one the ride defers to itself. So power answers from the claim — off,
  # instantly — and every other read passes to the real fog model the first
  # time anything asks for it. The ride's own steps read the real machine
  # through find_real_vm_by_uuid and never meet this class.
  class BootdiskRideMachine
    def initialize(compute_resource, uuid)
      @compute_resource = compute_resource
      @uuid = uuid
    end

    # The fog hypervenum value a stopped machine carries; PowerManager maps
    # its to_s to 'off'.
    def state
      :Off
    end

    def reload
      self
    end

    def ready?
      false
    end

    # A start landing mid-ride is exactly what the deferral exists for: ask
    # the compute resource, which marks the ride while the claim is live and
    # powers on for real if the ride released between the read and this call.
    def start
      @compute_resource.start_vm(@uuid)
    end

    def nil?
      false
    end

    def respond_to_missing?(method_name, include_private = false)
      real_vm.respond_to?(method_name, include_private) || super
    end

    # Ruby 3 keeps keywords separate from positional hashes: a *args-only
    # proxy folds vm.teardown(delete_vhd_paths:, underlying:) into one
    # positional Hash, and fog's keywords-only teardown answers ArgumentError.
    def method_missing(method_name, *args, **kwargs, &block)
      if real_vm.respond_to?(method_name)
        real_vm.public_send(method_name, *args, **kwargs, &block)
      else
        super
      end
    end

    private

    def real_vm
      @real_vm ||= @compute_resource.find_real_vm_by_uuid(@uuid)
    end
  end
end
