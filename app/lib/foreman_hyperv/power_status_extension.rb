# frozen_string_literal: true

module ForemanHyperv
  # Marks the power read of the Hosts page as the status window (see StatusWindow), so the
  # finder may answer from the cache.
  module PowerStatusExtension
    def power_state(*args)
      ForemanHyperv::StatusWindow.open { super }
    end
  end
end
