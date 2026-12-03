# frozen_string_literal: true

module ForemanHyperv
  # Raised when this plugin version refuses an operation outright (create,
  # destroy, disk removal); lifting the refusal requires a code change.
  class OperationRefused < Foreman::Exception
  end
end
