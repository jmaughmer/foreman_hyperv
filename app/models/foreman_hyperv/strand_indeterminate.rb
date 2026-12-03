# frozen_string_literal: true

module ForemanHyperv
  # Raised when a fog write succeeded indeterminate: the role cannot be
  # confirmed applied or absent, so destructive rollback is refused.
  class StrandIndeterminate < Foreman::Exception
  end
end
