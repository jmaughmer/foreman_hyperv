# frozen_string_literal: true

module ForemanHyperv
  # The transport-flap read shape shared by the cluster listing and the role
  # index: two asks a pause apart, and a read that raises through every attempt
  # re-raises the original error — a failed read, never an empty answer.
  module FlapRetry
    private

    # The including class supplies #flap_pause: one shared pause for every
    # mechanism that waits out the same transport flap.
    def read_through_flap
      yield
    rescue StandardError
      flap_pause
      yield
    end
  end
end
