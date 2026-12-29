# frozen_string_literal: true

module ForemanHyperv
  # The machine while its boot disk transfer runs. Core reads a machine inside a 15 second
  # limit, which a slow link exceeds. The plugin created the machine off and holds back its
  # start, so this answers off without a read; everything else reads the real machine.
  class BootdiskRideMachine < LazyMachineProxy
    # start_vm holds the start back while the transfer runs, and starts the machine otherwise.
    def start
      @compute_resource.start_vm(@uuid)
    end

    # Off while the transfer runs. After it, the state is read each time.
    def state
      return :Off if live_ride?

      fresh_real_vm.state
    end

    def ready?
      return false if live_ride?

      fresh_real_vm.ready?
    end

    def reload
      return self if live_ride?

      @real_vm = nil
      real_vm.reload
    end

    private

    def live_ride?
      @compute_resource.bootdisk_ride.active?(@uuid).present?
    end

    def perform_read
      @compute_resource.find_vm_for_change(@uuid)
    end

    def fresh_real_vm
      @real_vm = nil
      real_vm
    end
  end
end
