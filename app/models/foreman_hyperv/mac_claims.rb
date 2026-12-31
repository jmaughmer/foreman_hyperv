# frozen_string_literal: true

module ForemanHyperv
  # Keeps two creates that run at the same time from picking one MAC: neither sees
  # the other's machine, so each claims an address in the shared cache first.
  # A claim is never released, only expired. Another create may still work from an
  # inventory it read before this machine existed.
  class MacClaims
    PREFIX = 'foreman_hyperv/mac_claim/'
    TTL = 1.hour

    def initialize(logger)
      @logger = logger
      @answering = true
    end

    # False when another create holds the address. A cache that does not answer
    # blocks nothing.
    def take(mac)
      return true unless @answering

      key = "#{PREFIX}#{mac}"
      return true if Rails.cache.write(key, true, unless_exist: true, expires_in: TTL)
      return false if Rails.cache.exist?(key)

      stop('it kept no claim')
    rescue StandardError => e
      stop(e.class)
    end

    # The range has nothing else left, so an address another create claimed is used.
    def share(mac)
      @logger.warn "Every free MAC of the host's range is claimed; using #{mac}, which another create claimed"
    end

    private

    def stop(reason)
      @answering = false
      @logger.warn "MAC claims are off for this create, because the cache does not answer: #{reason}"
      true
    end
  end
end
