# frozen_string_literal: true

module ForemanHyperv
  # Makes names and error text safe for a message and the log. Foreman::Exception formats its
  # message again, so a % in a value would raise an error there.
  module Text
    module_function

    # % is deleted (a refusal template's placeholders belong to the template,
    # never to a value), non-printables stripped, length bounded.
    def sanitize(text)
      text.to_s.gsub(/[^[:print:]]/, '').delete('%').truncate(200)
    end
  end
end
