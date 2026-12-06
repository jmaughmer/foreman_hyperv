# frozen_string_literal: true

module ForemanHyperv
  # Identifiers and error text kept safe for a sprintf target and the log:
  # a refusal reaches Foreman::Exception#message, which runs the message
  # through `_(...) % params`, so a stray % in an interpolated value crashes
  # the read, and control characters ride onto operator screens.
  module Text
    module_function

    # % is deleted (a refusal template's placeholders belong to the template,
    # never to a value), non-printables stripped, length bounded.
    def sanitize(text)
      text.to_s.gsub(/[^[:print:]]/, '').delete('%').truncate(200)
    end
  end
end
