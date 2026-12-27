# frozen_string_literal: true

require 'test_helper'

# The console route rides core's compute-resources controller. Exercise the
# action directly and, when Foreman is booted, its route and authorization.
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

class ConsoleVmActionTest < ActiveSupport::TestCase
  VM_UUID = '94f8b7b0-2a1d-4a1d-9f2e-6c0f1d2e3a4b'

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

  def controller_for(resource, vm_id: VM_UUID, id: '7')
    controller = Api::V2::ComputeResourcesController.new
    controller.instance_variable_set(:@compute_resource, resource)
    controller.stubs(:params).returns(
      ActionController::Parameters.new(action: 'console_vm', vm_id: vm_id, id: id)
    )
    controller
  end

  def hyperv_resource
    ForemanHyperv::Hyperv.new(
      name: 'hv-cr', url: 'http://hv.example.com:5985/wsman', user: 'u', password: 'p'
    )
  end

  def expects_render_error(controller, status, message)
    controller.expects(:render_error).with(:custom_error, status: status, locals: { message: message })
    controller.expects(:render).never
  end

  def test_the_action_module_is_included_on_the_core_controller
    assert_includes Api::V2::ComputeResourcesController.ancestors, ForemanHyperv::ConsoleAction
  end

  def test_the_route_accepts_a_numeric_resource_id
    recognized = Rails.application.routes.recognize_path(
      "/api/v2/compute_resources/7/available_virtual_machines/#{VM_UUID}/console",
      method: :get
    )

    assert_equal 'api/v2/compute_resources', recognized[:controller]
    assert_equal 'console_vm', recognized[:action]
    assert_equal '7', recognized[:id]
    assert_equal VM_UUID, recognized[:vm_id]
  end

  def test_the_route_accepts_a_named_resource_and_an_opaque_vm_id
    recognized = Rails.application.routes.recognize_path(
      '/api/v2/compute_resources/hv-cr/available_virtual_machines/not-a-guid/console',
      method: :get
    )

    assert_equal 'api/v2/compute_resources', recognized[:controller]
    assert_equal 'console_vm', recognized[:action]
    assert_equal 'hv-cr', recognized[:id]
    assert_equal 'not-a-guid', recognized[:vm_id]
  end

  def test_the_permissions_override_selects_the_vm_console_permission_and_scope
    controller = controller_for(hyperv_resource)

    assert_equal :console, controller.action_permission
    assert_equal 'compute_resources_vms', controller.controller_permission
  end

  def test_a_running_hyperv_vm_renders_its_console_descriptor
    cr = hyperv_resource
    descriptor = { type: 'hyperv', vm_id: VM_UUID, rdp: 'full address:s:hv.example.com' }
    cr.stubs(:console).with(VM_UUID).returns(descriptor)
    controller = controller_for(cr)
    controller.expects(:render).with(json: descriptor)

    controller.console_vm
  end

  def test_a_resource_of_another_provider_is_answered_unprocessable
    other = stub('vmware-cr', name: 'other-cr')
    other.stubs(:is_a?).with(ForemanHyperv::Hyperv).returns(false)
    controller = controller_for(other)

    expects_render_error(controller, :unprocessable_entity,
                         'other-cr is not a Hyper-V compute resource.')
    controller.console_vm
  end

  def test_missing_and_malformed_vm_identifiers_are_answered_not_found
    ps_output = stub(stdout: '', stderr: 'Hyper-V was unable to find a virtual machine with id "x".', exitcode: 1)
    ps_missing = Fog::Hyperv::Errors::PSError.new(ps_output, 'Get-VM')
    errors = [ActiveRecord::RecordNotFound.new, Fog::Errors::NotFound.new,
              ForemanHyperv::UnsafeIdentifier.new('bad id'), ps_missing]
    errors.each do |error|
      cr = hyperv_resource
      cr.stubs(:console).with(VM_UUID).raises(error)
      controller = controller_for(cr)

      expects_render_error(controller, :not_found,
                           "Virtual machine #{VM_UUID} was not found on hv-cr.")
      controller.console_vm
    end
  end

  def test_an_operation_refusal_is_answered_unprocessable_with_its_text
    cr = hyperv_resource
    cr.stubs(:console).with(VM_UUID).raises(ForemanHyperv::OperationRefused, 'Console is off.')
    controller = controller_for(cr)

    controller.expects(:render_error).with do |type, options|
      type == :custom_error &&
        options[:status] == :unprocessable_entity &&
        options[:locals][:message].include?('Console is off.')
    end
    controller.expects(:render).never
    controller.console_vm
  end

  def test_a_host_failure_is_sanitized_and_logged
    cr = hyperv_resource
    cr.stubs(:console).with(VM_UUID).raises(Fog::Hyperv::Errors::ServiceError, "no answer\n100% failed")
    logger = mock('logger')
    logger.expects(:warn).with do |message|
      message.include?('ServiceError') && message.include?('no answer') && message.exclude?("\n")
    end
    Rails.stubs(:logger).returns(logger)
    controller = controller_for(cr)

    controller.expects(:render_error).with do |type, options|
      next false unless type == :custom_error && options[:status] == :unprocessable_entity

      message = options[:locals][:message]
      assert_includes message, 'hv-cr did not answer the console request:'
      assert_includes message, 'no answer'
      refute_includes message, "\n"
      refute_includes message, '%'
      true
    end
    controller.console_vm
  end

  def test_resource_scope_uses_the_console_vm_permission
    controller = controller_for(hyperv_resource)
    relation = ComputeResource.none
    scope = stub('authorized compute resources', all: relation)
    ComputeResource.expects(:authorized).with('console_compute_resources_vms', ComputeResource).returns(scope)

    assert_equal [], controller.send(:resource_scope).to_a
  end

  def test_an_out_of_scope_resource_raises_not_found
    controller = controller_for(hyperv_resource)
    scope = stub('empty authorized scope', empty?: true)
    controller.stubs(:resource_scope).returns(scope)

    assert_raises(ActiveRecord::RecordNotFound) { controller.find_resource_for_console_vm }
  end

  def test_a_named_resource_is_found_through_the_scoped_lookup
    cr = hyperv_resource
    controller = controller_for(cr, id: 'hv-cr')
    friendly = stub('friendly scope')
    friendly.expects(:find).with('hv-cr').returns(cr)
    scope = stub('authorized compute resources', empty?: false, friendly: friendly)
    controller.stubs(:resource_scope).returns(scope)

    controller.find_resource_for_console_vm

    assert_equal cr, controller.instance_variable_get(:@compute_resource)
  end

  def test_a_non_admin_user_with_only_the_console_vm_permission_is_authorized
    user = denied = role = nil
    User.as_anonymous_admin do
      perm = Permission.find_or_create_by!(name: 'console_compute_resources_vms',
                                           resource_type: 'ComputeResource')
      role = Role.create!(name: "console-vm-only-#{SecureRandom.hex(4)}")
      Filter.create!(role: role, permissions: [perm])
      auth_source = AuthSourceInternal.first || AuthSourceInternal.create!(name: 'Internal')
      user = User.create!(login: "console-only-#{SecureRandom.hex(4)}",
                          admin: false, auth_source: auth_source,
                          password: 'secret-pass-1234', roles: [role])
      denied = User.create!(login: "console-denied-#{SecureRandom.hex(4)}",
                            admin: false, auth_source: auth_source,
                            password: 'secret-pass-1234')
    end

    assert user.allowed_to?(controller: 'api/v2/compute_resources', action: 'console_vm')
    refute denied.allowed_to?(controller: 'api/v2/compute_resources', action: 'console_vm')
  ensure
    User.as_anonymous_admin do
      denied&.destroy
      user&.destroy
      role&.destroy
    end
  end
end
