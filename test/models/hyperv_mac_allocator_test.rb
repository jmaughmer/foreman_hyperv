# frozen_string_literal: true

require 'test_helper'
require 'active_support/test_case'
require 'zlib'

ENV['RAILS_ENV'] = 'test'
unless defined?(FOREMAN_BOOT)
  FOREMAN_BOOT = [
    File.expand_path('../../config/environment.rb', __dir__),
    File.expand_path('../../../config/environment.rb', __dir__),
    File.expand_path('../../../../config/environment.rb', __dir__)
  ].find { |path| File.exist?(path) }
end
require FOREMAN_BOOT if FOREMAN_BOOT && !(defined?(Rails) && Rails.application)

require 'fog/hyperv' if FOREMAN_BOOT || (defined?(Rails) && Rails.application)

class HypervMacAllocatorTest < ActiveSupport::TestCase
  FIRST = 0x00155D1FD200

  def setup
    skip 'Needs a booted Foreman (rake test:plugins).' unless FOREMAN_BOOT || (defined?(Rails) && Rails.application)
  end

  def allocator(size: 256, taken: [], seed: 'web01')
    ForemanHyperv::MacAllocator.new([FIRST, FIRST + size - 1], taken: taken, seed: seed)
  end

  # Everything the allocator still has, in its order.
  def drain(source) = Array.new(300) { source.next_free }.compact

  def mac(offset) = format('%012X', FIRST + offset)

  def test_it_offers_every_address_once_from_the_start_the_name_gives
    start = Zlib.crc32('web01') % 256

    assert_equal(Array.new(256) { |i| mac((start + i) % 256) }, drain(allocator))
  end

  def test_the_same_name_walks_the_same_way_and_another_name_starts_elsewhere
    assert_equal allocator.next_free, allocator.next_free
    assert_not_equal allocator.next_free, allocator(seed: 'web02').next_free
  end

  def test_taken_addresses_are_skipped_in_every_spelling
    taken = ['00:15:5d:1f:d2:00', '00-15-5D-1F-D2-01', '00155d1fd202']

    assert_equal [mac(3)], drain(allocator(size: 4, taken: taken))
  end

  def test_blank_and_unset_addresses_take_nothing
    assert_equal 4, drain(allocator(size: 4, taken: [nil, '', '000000000000', 'invalid'])).size
  end

  def test_a_full_or_unknown_range_answers_nil
    assert_nil allocator(size: 2, taken: [mac(0), mac(1)]).next_free
    assert_nil ForemanHyperv::MacAllocator.new(nil, taken: [], seed: 'web01').next_free
  end
end
