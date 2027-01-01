# frozen_string_literal: true

require 'test_helper'
require 'active_support/test_case'

# Direct-mode storage-domain listings and the empty resource-pool answer.
ENV['RAILS_ENV'] = 'test'
unless defined?(FOREMAN_BOOT)
  FOREMAN_BOOT = [
    File.expand_path('../../config/environment.rb', __dir__),
    File.expand_path('../../../config/environment.rb', __dir__),
    File.expand_path('../../../../config/environment.rb', __dir__)
  ].find { |path| File.exist?(path) }
end
require FOREMAN_BOOT if FOREMAN_BOOT && !(defined?(Rails) && Rails.application)

class HypervClusterInventoryTest < ActiveSupport::TestCase
  def setup
    unless FOREMAN_BOOT || (defined?(Rails) && Rails.application)
      skip 'Needs a booted Foreman (rake test:plugins): these cover direct cluster inventory.'
    end
    require 'mocha/minitest'
  end

  def build_cr
    ForemanHyperv::Hyperv.new(name: 'direct-cr', url: 'http://hv.example:5985/wsman', user: 'u', password: 'p')
  end

  def domain(name, id)
    ForemanHyperv::Hyperv::ApiStorageDomain.new(name, id, nil, nil, nil)
  end

  def test_unscoped_storage_domains_cover_every_cluster_without_duplicates
    cr = build_cr
    first = domain('Volume1', 'C:\\ClusterStorage\\Volume1')
    second = domain('Volume2', 'C:\\ClusterStorage\\Volume2')
    clusters = [stub('cluster-1', name: 'cluster-1'), stub('cluster-2', name: 'cluster-2')]
    cr.stubs(:clusters).returns(clusters)
    cr.stubs(:placement_storage_domains).with(clusters.first).returns([[first], []])
    cr.stubs(:placement_storage_domains).with(clusters.last).returns([[first, second], []])

    assert_equal [first, second], cr.direct_available_storage_domains(nil)
  end

  def test_unscoped_storage_domains_on_a_standalone_host_answer_empty
    cr = build_cr
    cr.stubs(:clusters).returns([])
    cr.expects(:placement_storage_domains).with(nil).returns([[], []])

    assert_equal [], cr.direct_available_storage_domains(nil)
  end

  def test_available_resource_pools_answers_empty
    cr = build_cr

    assert_equal [], cr.available_resource_pools
    assert_equal [], cr.available_resource_pools('c1')
  end
end
