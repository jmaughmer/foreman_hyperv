# frozen_string_literal: true

module ForemanHyperv
  # The machine the power window answers with while a status-only read runs:
  # the badge's timeout budget is spent on ONE fleet read, never per machine —
  # in every mode (SCVMM control plane, stand-alone node, or the cluster's
  # per-node fan-out). The tri-state lookup decides the answer — a known state
  # answers from the window, a proven absence delegates to the real read, and
  # an unavailable window answers nil: Foreman renders the machine's power as
  # unknown without dialing it. Every other read passes to the real fog model
  # the first time anything asks for it.
  class StatusMachine < LazyMachineProxy
    def ready?
      verdict, state = power_lookup
      case verdict
      when :known then state == :Running
      when :missing then real_vm.ready?
      end
    end

    # The window's answer rides the same tri-state: a known state answers,
    # an absence delegates, and an unavailable window answers nil — the
    # caller's status output renders unknown, never a guess.
    def state
      verdict, state = power_lookup
      case verdict
      when :known then state
      when :missing then real_vm.state
      end
    end

    # The reload re-evaluates the window (the cache read, never the wire) —
    # a status-only request must never turn a reload into a dial.
    def reload
      @power_lookup = nil
      self
    end

    private

    def power_lookup
      @power_lookup ||= compute_resource.power_state_lookup(uuid)
    end

    def perform_read
      compute_resource.find_real_vm_by_uuid(uuid)
    end
  end
end
