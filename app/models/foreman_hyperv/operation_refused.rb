# frozen_string_literal: true

module ForemanHyperv
  # Raised when this plugin version refuses an operation (create, destroy,
  # disk removal); unless the refusal text says otherwise, the next attempt
  # re-evaluates it.
  class OperationRefused < Foreman::Exception
  end
end
