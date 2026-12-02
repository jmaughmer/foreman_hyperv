# frozen_string_literal: true

module ForemanHyperv
  # A compute-resource cache whose SHORT entry lifetime must not shorten the
  # shared cache scope. Core's cache_scope writes the scope key with the
  # calling instance's own expiry, and the scope value is a per-process uuid
  # published only through that key: a five-minute cache re-publishing the
  # scope every five minutes orphans every longer-lived entry the moment it
  # expires — measured live, where a three-minute-old warm answer missed and
  # a full redial followed. Entries expire young here; the scope keeps the
  # lifetime core would have given it.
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
