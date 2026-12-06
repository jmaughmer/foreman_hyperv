# frozen_string_literal: true

module ForemanHyperv
  # The transport-flap read shape shared by the cluster listing and the role
  # index: two asks a pause apart, and a read that raises through every attempt
  # re-raises the original error — a failed read, never an empty answer.
  module FlapRetry
    # The cap on asks that wait out ONE transport flap: two asks a pause
    # apart. The cap keeps a true outage at one pause with the same honest
    # answer.
    FLAP_READ_ATTEMPTS = 2

    private

    # The including class supplies #flap_pause: one shared pause for every
    # mechanism that waits out the same transport flap.
    def read_through_flap(attempts)
      (1..attempts).each do |attempt|
        return yield
      rescue StandardError
        raise if attempt >= attempts

        flap_pause
      end
    end
  end
end
