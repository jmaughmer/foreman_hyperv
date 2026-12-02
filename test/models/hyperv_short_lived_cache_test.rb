# frozen_string_literal: true

require 'test_helper'

# Core's ComputeResourceCache publishes the per-resource cache scope — a
# per-process uuid readable only through the scope key — and re-writes that
# key with whatever expiry the calling cache instance carries. A short-lived
# cache therefore re-publishes the scope short-lived: when it expires, every
# longer-lived entry written under the old scope (three-minute-old warm
# answers measured live) turns into unreachable garbage and the resource
# redials. ForemanHyperv::ShortLivedCache expires entries young while the
# scope keeps the lifetime core itself would give it.
class HypervShortLivedCacheTest < ActiveSupport::TestCase
  SCOPE_TTL = 180.minutes
  ENTRY_TTL = 5.minutes

  def build_cr
    cr = ForemanHyperv::Hyperv.new(name: 'lab-cr', url: 'http://192.0.2.5:5985/wsman', user: 'u', password: 'p')
    cr.stubs(:persisted?).returns(true)
    cr
  end

  def build_cache(cr = build_cr)
    ForemanHyperv::ShortLivedCache.new(cr, entry_duration: ENTRY_TTL)
  end

  def test_entries_carry_the_short_lifetime
    cache = build_cache
    Rails.cache.stubs(:read).returns({})
    # The scope key's own write rides through; only the entry write is graded.
    Rails.cache.stubs(:write)
    Rails.cache.expects(:write).with do |key, _value, options|
      key.to_s.include?('hypervisor-attrs') && options[:expires_in] == ENTRY_TTL
    end

    cache.write('hypervisor-attrs', { 'name' => 'x' })
  end

  def test_the_shared_scope_keeps_the_core_lifetime
    cache = build_cache
    scope_key = "compute_resource_#{cache.compute_resource.id}-cache_scope_key"
    Rails.cache.expects(:fetch)
               .with(scope_key, has_entries(expires_in: SCOPE_TTL))
               .returns('a-scope-uuid')
    Rails.cache.stubs(:read).returns({})

    cache.read('hypervisor-attrs')
  end

  def test_a_miss_fills_through_the_short_lifetime
    cache = build_cache
    Rails.cache.stubs(:read).returns(nil)
    Rails.cache.stubs(:fetch).returns('a-scope-uuid')
    Rails.cache.expects(:write).with do |_key, _value, options|
      options[:expires_in] == ENTRY_TTL
    end

    assert_equal({ 'fresh' => true }, cache.cache('switches') { { 'fresh' => true } })
  end

  def test_the_resources_short_lived_reads_build_on_the_short_lived_class
    cr = build_cr
    cr.stubs(:hyperv_cache_ttl_seconds).returns(nil)
    assert_kind_of ForemanHyperv::ShortLivedCache, cr.send(:cluster_verdict_cache)

    cluster = build_cr
    cluster.stubs(:cluster_endpoint?).returns(true)
    assert_kind_of ForemanHyperv::ShortLivedCache, cluster.send(:cache)

    plain = build_cr
    plain.stubs(:cluster_endpoint?).returns(false)
    assert_kind_of ComputeResourceCache, plain.send(:cache)
    assert_not_kind_of ForemanHyperv::ShortLivedCache, plain.send(:cache)
  end
end
