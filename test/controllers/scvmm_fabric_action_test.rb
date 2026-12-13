# frozen_string_literal: true

require 'test_helper'

# The scvmm_fabric route rides core's compute-resources controller, so every
# resource core lists can be asked for it — the guard answers a resource of
# another provider, or this provider in direct mode, as the wrong request it
# is (422) instead of the NoMethodError 500 a bare fabric read would hand
# back, and a fabric read that failed is a 422 too. Both arms run against an
# instantiated controller here; the authorization and lookup ahead of them are
# core's and the prepended module's, tested by their own contract.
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

class ScvmmFabricActionTest < ActiveSupport::TestCase
  def setup
    unless FOREMAN_BOOT || (defined?(Rails) && Rails.application)
      skip 'Needs a booted Foreman (rake test:plugins): the action lives on core\'s API controller.'
    end
    begin
      require 'mocha/minitest'
    rescue LoadError
      skip 'mocha is not available outside the Foreman test bundle.'
    end
    skip 'the API controller is not loaded' unless defined?(Api::V2::ComputeResourcesController)
  end

  def controller_for(resource)
    controller = Api::V2::ComputeResourcesController.new
    controller.instance_variable_set(:@compute_resource, resource)
    controller
  end

  def build_scvmm_cr
    cr = ForemanHyperv::Hyperv.new(name: 'scvmm-cr', url: 'http://vmm.example:5985/wsman', user: 'u', password: 'p')
    cr.hyperv_management_mode = 'scvmm'
    cr
  end

  def test_the_action_module_is_included_on_the_core_controller
    assert_includes Api::V2::ComputeResourcesController.ancestors,
                    ForemanHyperv::ScvmmFabricAction,
                    'the engine must include the action module onto core\'s controller'
  end

  def test_a_resource_of_another_provider_is_answered_unprocessable
    other = stub('vmware-cr', name: 'other-cr')
    other.stubs(:is_a?).with(ForemanHyperv::Hyperv).returns(false)

    controller = controller_for(other)
    controller.expects(:render_error).with(
      :custom_error,
      status: :unprocessable_entity,
      locals: { message: 'other-cr is not a Hyper-V compute resource.' }
    )
    controller.expects(:render).never

    controller.send(:scvmm_fabric)
  end

  def test_a_direct_mode_resource_is_answered_unprocessable
    cr = ForemanHyperv::Hyperv.new(name: 'direct-cr', url: 'http://hv.example:5985/wsman', user: 'u', password: 'p')

    controller = controller_for(cr)
    controller.expects(:render_error).with(
      :custom_error,
      status: :unprocessable_entity,
      locals: { message: 'direct-cr is a Hyper-V compute resource in direct mode: the SCVMM fabric ' \
                         'exists only when its management mode is scvmm.' }
    )
    controller.expects(:render).never

    controller.send(:scvmm_fabric)
  end

  def test_an_scvmm_resource_renders_its_fabric
    cr = build_scvmm_cr
    fabric = { clusters: [{ name: 'hv-cluster.example.com' }] }
    cr.stubs(:scvmm_fabric).with(fresh: false).returns(fabric)

    controller = controller_for(cr)
    controller.stubs(:params).returns({})
    controller.expects(:render).with(:scvmm_fabric, layout: false)

    controller.send(:scvmm_fabric)

    assert_equal fabric, controller.instance_variable_get(:@scvmm_fabric)
  end

  def test_a_fabric_read_that_failed_is_answered_unprocessable_not_a_server_error
    cr = build_scvmm_cr
    cr.stubs(:scvmm_fabric).raises(Fog::Hyperv::Errors::ServiceError, 'no answer')

    # The log carries the class AND the sanitized first line of the message.
    logger = mock('logger')
    logger.expects(:warn).with do |message|
      message.include?('ServiceError') && message.include?('no answer')
    end
    Rails.stubs(:logger).returns(logger)

    controller = controller_for(cr)
    controller.stubs(:params).returns({})
    controller.expects(:render_error).with(
      :custom_error,
      status: :unprocessable_entity,
      locals: { message: 'scvmm-cr did not answer its SCVMM fabric.' }
    )
    controller.expects(:render).never

    controller.send(:scvmm_fabric)
  end
end
