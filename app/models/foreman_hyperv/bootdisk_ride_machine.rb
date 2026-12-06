# frozen_string_literal: true

module ForemanHyperv
  # The machine a boot disk ride answers with while its claim is live. Core's
  # PowerManager::Virt constructor dials find_vm_by_uuid inside a hard
  # 15-second Timeout before any provider hook runs, and one WinRM round trip
  # on a satellite link exceeds that budget. The ride knows this machine's
  # power state without asking the node: it created the machine off, its
  # attach gate refuses anything but off, and the only start during the ride
  # is the one the ride defers to itself. So power answers from the claim —
  # off, instantly — and every other read passes to the real fog model the
  # first time anything asks for it. The ride's own steps read the real
  # machine through find_real_vm_by_uuid and never meet this class.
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
      @compute_resource.live_bootdisk_ticket(@uuid).present?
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
