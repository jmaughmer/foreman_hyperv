# frozen_string_literal: true

module ForemanHyperv
  # The machine while its boot disk transfer runs. Core reads a machine inside a 15 second
  # limit, which a slow link exceeds. The plugin created the machine off and holds back its
  # start, so this answers off without a read; everything else reads the real machine.
  class BootdiskRideMachine < LazyMachineProxy
    # A start landing mid-ride is exactly what the deferral exists for: ask
    # the compute resource, which marks the ride while the claim is live and
    # powers on for real if the ride released between the read and this call.
    def start
      @compute_resource.start_vm(@uuid)
    end

    # While the ride lives its own steps keep the machine off until the media
    # is mounted, so power answers from the claim. Once the claim is gone the
    # proxy must stop claiming :Off — the ride is over and the real read,
    # fresh every time, is the only answer.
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
