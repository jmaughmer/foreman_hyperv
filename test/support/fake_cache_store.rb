# frozen_string_literal: true

module TestSupport
  # A Rails.cache stand-in: a deterministic hash store honoring the
  # single-flight write, so the cache budgets (cold/warm/invalidated) are
  # counted, not inferred from the environment's own store.
  #
  # RedisCacheStore/MemCacheStore only increment values written with raw: true.
  # The fake enforces the same rule so a generation counter written without
  # raw: true fails the claim closed exactly like a real deployment does.
  class FakeCacheStore
    attr_reader :store

    def initialize
      @store = {}
      @raw_keys = {}
    end

    # Foreman's own test teardown clears Rails.cache, which is this store here.
    def clear(*)
      @store.clear
      @raw_keys.clear
    end

    def read(key, **_opts)
      @store[key]
    end

    def write(key, value, options = nil, unless_exist: false, raw: false, **opts)
      options = (options || {}).merge(opts)
      unless_exist = options.fetch(:unless_exist, unless_exist)
      raw = options.fetch(:raw, raw)
      return false if unless_exist && @store.key?(key)

      @store[key] = value
      @raw_keys[key] = raw == true
      true
    end

    def increment(key, amount = 1, **_opts)
      raise NoMethodError, "increment unavailable for non-raw key #{key}" unless @raw_keys[key]

      value = @store.fetch(key, 0).to_i + amount
      @store[key] = value
      value
    end

    def delete(key, **_opts)
      existed = @store.key?(key)
      @store.delete(key)
      @raw_keys.delete(key)
      existed
    end

    def write_multi(entries, **opts)
      entries.each { |key, value| write(key, value, **opts) }
      true
    end
  end
end
