# frozen_string_literal: true

require 'test_helper'

# The keys that live outside Foreman's own cache scope. A changed key loses what is stored now.
class HypervCacheKeysTest < ActiveSupport::TestCase
  VM_ID = '94F8B7B0-2A1D-4A1D-9F2E-6C0F1D2E3A4B'

  setup do
    @cr = ForemanHyperv::Hyperv.new(name: 'test-cr', url: 'http://node1.example.com:5985/wsman',
                                    user: 'u', password: 'p')
    @cr.hyperv_node_overrides = 'node2 = 192.0.2.67'
    @cr.stubs(:id).returns(7)
  end

  test 'a route key holds the resource, the machine and the connection with its overrides' do
    fingerprint = @cr.send(:connection_fingerprint, @cr.hyperv_node_overrides)

    assert_equal "foreman_hyperv/cluster-machine-route/7/#{VM_ID.downcase}/#{fingerprint}",
                 @cr.send(:cluster_route_cache_key, VM_ID)
  end

  test 'the power state keys hold the resource and the connection' do
    fingerprint = @cr.send(:connection_fingerprint)

    assert_equal "foreman_hyperv/power-states/7/#{fingerprint}", @cr.send(:power_states_key)
    assert_equal "foreman_hyperv/power-states-inv/7/#{fingerprint}", @cr.send(:power_states_invalidation_key)
  end
end
