# frozen_string_literal: true

require 'zlib'

module ForemanHyperv
  # Allocates each free static MAC at most once; Hyper-V silently accepts duplicates.
  # Shared claims keep concurrent creates apart.
  class MacAllocator
    # The seed spreads machines across the range and stabilizes retries.
    def initialize(range, taken:, seed:, claims:)
      @first, last = range
      @size = range ? last - @first + 1 : 0
      @start = range ? Zlib.crc32(seed.to_s) % @size : 0
      @offset = 0
      @claims = claims
      @claimed_elsewhere = []
      @taken = taken.filter_map { |mac| FogExtensions::Hyperv::NetworkAdapter.bare_mac(mac) }.to_set
    end

    # Claimed addresses are the last resort once the range is exhausted.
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
