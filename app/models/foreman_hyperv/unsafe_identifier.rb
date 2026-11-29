# frozen_string_literal: true

module ForemanHyperv
  # Raised when an identifier is unsafe to carry to the hypervisor; deliberately
  # not a NotFound so it cannot be silently swallowed into a successful delete.
  class UnsafeIdentifier < Foreman::Exception
  end
end
