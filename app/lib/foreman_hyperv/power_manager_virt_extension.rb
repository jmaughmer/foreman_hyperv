# frozen_string_literal: true

module ForemanHyperv
  # Marks PowerManager::Virt's constructor as the power window: the only span
  # in which find_vm_by_uuid may answer a lazy stand-in instead of dialing a
  # WinRM session that cannot fit the constructor's hard 15-second Timeout.
  # The flag's ensure restores the previous value even when the timeout's
  # non-rescuable signal unwinds through the constructor.
  module PowerManagerVirtExtension
    def initialize(*args, **kwargs, &block)
      ForemanHyperv::PowerWindow.open { super }
    end
  end
end
