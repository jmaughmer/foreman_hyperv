# frozen_string_literal: true

module ForemanHyperv
  # Marks a span of code in the current thread or fiber. The previous state is
  # restored even when the span raises. The extending module names its own KEY.
  module IsolatedWindow
    def open
      previous = ActiveSupport::IsolatedExecutionState[self::KEY]
      ActiveSupport::IsolatedExecutionState[self::KEY] = true
      yield
    ensure
      ActiveSupport::IsolatedExecutionState[self::KEY] = previous
    end

    def open?
      ActiveSupport::IsolatedExecutionState[self::KEY] == true
    end
  end
end
