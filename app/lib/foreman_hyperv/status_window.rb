# frozen_string_literal: true

module ForemanHyperv
  # True while the Hosts page reads a power state. Only then may the finder answer from the
  # cached states; every other caller gets the real read. Built like PowerWindow.
  module StatusWindow
    extend IsolatedWindow

    KEY = :foreman_hyperv_status_window
  end
end
