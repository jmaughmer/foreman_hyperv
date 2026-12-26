# frozen_string_literal: true

module TestSupport
  # A Rails.cache stand-in: a deterministic hash store honoring the
  # single-flight write, so the cache budgets (cold/warm/invalidated) are
  # counted, not inferred from the environment's own store.
  class FakeCacheStore
    attr_reader :store

    delegate :delete, to: :store

    def initialize
      @store = {}
    end

    def read(key)
      @store[key]
    end

    def write(key, value, options = nil, unless_exist: false, **opts)
      options = (options || {}).merge(opts)
      unless_exist = options.fetch(:unless_exist, unless_exist)
      return false if unless_exist && @store.key?(key)

      @store[key] = value
      true
    end

    def increment(key, amount = 1, **_opts)
      value = @store.fetch(key, 0).to_i + amount
      @store[key] = value
      value
    end

    def write_multi(entries, **opts)
      entries.each { |key, value| write(key, value, **opts) }
      true
    end
  end
end
