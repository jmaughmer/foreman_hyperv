# frozen_string_literal: true

module ForemanHyperv
  # The span of a status-only read: core's PowerManager::PowerStatus#power_state
  # (the Hosts-page badge) is the one caller whose timeout budget the cached
  # stand-in must not blow — only inside it may the SCVMM finder answer the
  # power window's stand-in; every other caller gets the real read and its
  # real NotFound. The contract mirrors PowerWindow (the constructor span).
  module StatusWindow
    KEY = :foreman_hyperv_status_window

    def self.open
      previous = ActiveSupport::IsolatedExecutionState[KEY]
      ActiveSupport::IsolatedExecutionState[KEY] = true
      yield
    ensure
      ActiveSupport::IsolatedExecutionState[KEY] = previous
    end

    def self.open?
      ActiveSupport::IsolatedExecutionState[KEY] == true
    end
  end
end
