# frozen_string_literal: true

require 'test_helper'

# The switch_hosts route rides core's compute-resources controller, so every
# resource core lists can be asked for it — the guard answers a resource of
# another provider as the wrong request it is (422) instead of the
# NoMethodError 500 the bare map call used to hand back. Both arms of the
# action run against an instantiated controller here; the authorization and
# lookup ahead of them are core's and the prepended module's, tested by their
# own contract.
ENV['RAILS_ENV'] = 'test'
unless defined?(FOREMAN_BOOT)
  FOREMAN_BOOT = [
    File.expand_path('../../config/environment.rb', __dir__),
    File.expand_path('../../../config/environment.rb', __dir__),
    File.expand_path('../../../../config/environment.rb', __dir__)
  ].find { |path| File.exist?(path) }
end
require FOREMAN_BOOT if FOREMAN_BOOT && !(defined?(Rails) && Rails.application)

class SwitchHostsProviderGuardTest < ActiveSupport::TestCase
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

  def test_the_action_module_is_included_on_the_core_controller
    skip 'the API controller is not loaded' unless defined?(Api::V2::ComputeResourcesController)

    assert_includes Api::V2::ComputeResourcesController.ancestors,
                    ForemanHyperv::SwitchHostsAction,
                    'the engine must include the action module onto core\'s controller'
  end

  def test_a_resource_of_another_provider_is_answered_unprocessable
    other = stub('vmware-cr', name: 'other-cr')
    other.stubs(:is_a?).with(ForemanHyperv::Hyperv).returns(false)

    controller = controller_for(other)
    # Core's render_error takes an error NAME plus options whose :locals carry
    # the message; the exact-string locals assert is the pin that the message
    # arrives as text, never as the literal Hash format once produced.
    controller.expects(:render_error).with(
      :custom_error,
      status: :unprocessable_entity,
      locals: { message: 'other-cr is not a Hyper-V compute resource.' }
    )
    controller.expects(:render).never

    controller.send(:switch_hosts)
  end

  def test_an_scvmm_resource_is_answered_unprocessable
    cr = ForemanHyperv::Hyperv.new(name: 'scvmm-cr', url: 'http://vmm.example:5985/wsman',
                                   user: 'u', password: 'p')
    cr.hyperv_management_mode = 'scvmm'
    cr.expects(:switch_hosts_map).never

    controller = controller_for(cr)
    controller.expects(:render_error).with(
      :custom_error,
      status: :unprocessable_entity,
      locals: { message: 'scvmm-cr is an SCVMM-managed compute resource: the switch map answers ' \
                         'direct-mode nodes, and an SCVMM resource places its machines through the ' \
                         'SCVMM server — its fabric answers the host list.' }
    )
    controller.expects(:render).never

    controller.send(:switch_hosts)
  end

  def test_a_hyperv_resource_still_walks_the_map
    cr = ForemanHyperv::Hyperv.new(name: 'test-cr', url: 'http://hv.example:5985/wsman', user: 'u', password: 'p')
    cr.stubs(:switch_hosts_map).with(nil).returns({ 'NODE1' => ['LAN'] })
    cr.stubs(:endpoint_switch_list).returns([{ id: 'g', name: 'LAN' }])

    controller = controller_for(cr)
    controller.stubs(:params).returns({})
    controller.expects(:render).with(:switch_hosts, layout: false)

    controller.send(:switch_hosts)

    assert_equal({ 'NODE1' => ['LAN'] }, controller.instance_variable_get(:@switch_hosts))
    assert_equal [{ id: 'g', name: 'LAN' }], controller.instance_variable_get(:@endpoint_switches)
  end
end
