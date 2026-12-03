# frozen_string_literal: true

module ForemanHyperv
  # Taking a speculative listing lane: a lane that failed is named once and
  # answers nil, leaving the caller's live re-read as the degradation. Only a
  # failure of THAT read fails the page. The message keeps the lane's identity
  # so log greps name the lane that failed.
  module LaneTake
    module_function

    def take(resource_name, label, recovery)
      yield
    rescue StandardError => e
      Rails.logger.warn "The pipelined #{label} for #{resource_name} failed " \
                        "(#{e.class}: #{e.message.to_s.lines.first.to_s.strip}); #{recovery}"
      nil
    end
  end
end
