# frozen_string_literal: true

module ForemanHyperv
  # Marks PowerManager::Virt's constructor as the power window — the
  # contract lives in PowerWindow. The flag's ensure restores the previous
  # value even when the timeout's non-rescuable signal unwinds through the
  # constructor.
  module PowerManagerVirtExtension
    def initialize(*args, **kwargs, &block)
      ForemanHyperv::PowerWindow.open { super }
    end
  end
end
