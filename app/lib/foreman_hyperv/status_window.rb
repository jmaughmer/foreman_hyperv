# frozen_string_literal: true

module ForemanHyperv
  # The span of a status-only read: core's PowerManager::PowerStatus#power_state
  # (the Hosts-page badge) is the one caller whose timeout budget the cached
  # stand-in must not blow — only inside it may the SCVMM finder answer the
  # power window's stand-in; every other caller gets the real read and its
  # real NotFound. The contract mirrors PowerWindow (the constructor span).
  module StatusWindow
    extend IsolatedWindow

    KEY = :foreman_hyperv_status_window
  end
end
