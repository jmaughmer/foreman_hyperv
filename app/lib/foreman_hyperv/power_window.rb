# frozen_string_literal: true

module ForemanHyperv
  # The span of core's PowerManager::Virt constructor: the one caller whose hard
  # 15 s Timeout wraps find_vm_by_uuid. Only inside it may the finder answer a
  # lazy stand-in; every other caller gets the real read and its real NotFound.
  module PowerWindow
    extend IsolatedWindow

    KEY = :foreman_hyperv_power_window
  end
end
