# frozen_string_literal: true

module ForemanHyperv
  # A cache whose short lifetime does not shorten the shared scope. Core writes the scope key
  # with the lifetime of the caller, so a short one would drop every longer-lived entry with it.
  class ShortLivedCache < ComputeResourceCache
    attr_reader :entry_duration

    def initialize(compute_resource, entry_duration:)
      super(compute_resource)
      @entry_duration = entry_duration
    end

    def write(key, value)
      logger.debug "Storing in short-lived compute resource cache: #{key}"
      Rails.cache.write(cache_key + key.to_s, value,
                        expires_in: @entry_duration, race_condition_ttl: 1.minute)
    end
  end
end
