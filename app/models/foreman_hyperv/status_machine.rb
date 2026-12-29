# frozen_string_literal: true

module ForemanHyperv
  # The machine during a power read of the Hosts page. A known state answers from the cached
  # states, a missing machine is read for real, and when the states could not be read the power
  # is unknown. Everything else reads the real machine.
  class StatusMachine < LazyMachineProxy
    def ready?
      verdict, state = power_lookup
      case verdict
      when :known then state == :Running
      when :missing then real_vm.ready?
      end
    end

    # nil when the states could not be read; the page then shows the state as unknown.
    def state
      verdict, state = power_lookup
      case verdict
      when :known then state
      when :missing then real_vm.state
      end
    end

    # Looks at the cached states again, without a read.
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
