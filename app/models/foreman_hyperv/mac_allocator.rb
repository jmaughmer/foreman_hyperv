# frozen_string_literal: true

require 'zlib'

module ForemanHyperv
  # Hands out free static MACs from a host's address range, each at most once.
  # Hyper-V accepts a duplicate MAC silently, so every address already in use has
  # to be named here. It reads nothing itself.
  # +claims+ keeps creates that run at the same time apart; see MacClaims.
  class MacAllocator
    # +range+ is the host's first and last address as integers, or nil when the host
    # did not answer. +seed+ is the machine name: it spreads machines across the range
    # and lets a retried create try the same addresses again.
    def initialize(range, taken:, seed:, claims:)
      @first, last = range
      @size = range ? last - @first + 1 : 0
      @start = range ? Zlib.crc32(seed.to_s) % @size : 0
      @offset = 0
      @claims = claims
      @claimed_elsewhere = []
      @taken = taken.filter_map { |mac| FogExtensions::Hyperv::NetworkAdapter.bare_mac(mac) }.to_set
    end

    # The next free address as bare hex, or nil once the range is used up. An address
    # that another create claimed is the last resort.
    def next_free
      while @offset < @size
        candidate = format('%012X', @first + ((@start + @offset) % @size))
        @offset += 1
        next if @taken.include?(candidate)
        return candidate if @claims.take(candidate)

        @claimed_elsewhere << candidate
      end
      @claimed_elsewhere.shift&.tap { |mac| @claims.share(mac) }
    end
  end
end
