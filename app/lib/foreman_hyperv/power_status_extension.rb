# frozen_string_literal: true

module ForemanHyperv
  # Marks the Hosts-page power-status read as the status window — the
  # contract lives in StatusWindow. The badge's timeout wraps the whole ping,
  # so only inside it may the SCVMM finder answer the cached stand-in; the
  # flag's ensure restores the previous value even when the timeout's
  # non-rescuable signal unwinds through the read.
  module PowerStatusExtension
    def power_state(*args)
      ForemanHyperv::StatusWindow.open { super }
    end
  end
end
