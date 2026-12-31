# frozen_string_literal: true

require 'test_helper'

# The checkpoint delete route: one checkpoint of one machine, behind the
# compute-resources-VMs destroy permission — no new permission is registered
# for it. The suite pins the permission borrowing, the show-page return, and
# the sanitized flash: the raw wire words can name paths, accounts, and
# internals the browser must not see.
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

class CheckpointsControllerTest < ActiveSupport::TestCase
  VM_UUID = '94f8b7b0-2a1d-4a1d-9f2e-6c0f1d2e3a4b'
  CP_ID = '11111111-2222-3333-4444-555555555555'
  SHOW_PATH = '/compute_resources/7/vms/94f8b7b0-2a1d-4a1d-9f2e-6c0f1d2e3a4b'

  def setup
    unless FOREMAN_BOOT || (defined?(Rails) && Rails.application)
      skip 'Needs a booted Foreman (rake test:plugins): the route lives in the plugin router.'
    end
    begin
      require 'mocha/minitest'
    rescue LoadError
      skip 'mocha is not available outside the Foreman test bundle.'
    end
    skip 'the controller is not loaded' unless defined?(ForemanHyperv::CheckpointsController)
  end

  def controller_for(action: 'destroy')
    controller = ForemanHyperv::CheckpointsController.new
    controller.params = ActionController::Parameters.new(
      action: action, compute_resource_id: 7, id: VM_UUID, checkpoint_id: CP_ID
    ).permit!
    # The bare instance carries no request: the real url helper resolves its
    # host off the request, so the show-page path the action returns to is
    # stubbed — the production controller answers it from its own request.
    controller.stubs(:compute_resource_vm_path).returns(SHOW_PATH)
    controller
  end

  def test_the_route_borrows_the_machine_destroy_permission
    controller = controller_for

    assert_equal 'destroy_compute_resources_vms', controller.current_permission,
                 'the checkpoint delete IS the machine-destroy permission\'s scope — no new permission'
    assert_equal({ controller: 'compute_resources_vms', action: 'destroy' },
                 controller.send(:path_to_authenticate),
                 'the authorize path resolves onto the controller the permission names')
  end

  def test_destroy_removes_the_checkpoint_and_returns_to_the_show_page
    controller = controller_for
    cr = stub('cr', name: 'hv-cr')
    cr.expects(:find_vm_by_uuid).never
    cr.expects(:remove_vm_checkpoint).with(VM_UUID, CP_ID).returns(stub('vm', name: 'web1'))
    controller.instance_variable_set(:@compute_resource, cr)
    controller.expects(:success).with do |message|
      message.include?('web1') && message.include?('removed')
    end
    controller.expects(:redirect_to).with(SHOW_PATH)

    controller.destroy
  end

  def test_a_failed_removal_flashes_the_sanitized_words_and_returns
    controller = controller_for
    cr = stub('cr', name: 'hv-cr')
    cr.expects(:remove_vm_checkpoint).raises(Fog::Hyperv::Errors::ServiceError, "bad\nC:\\VMs\\x 100% done")
    controller.instance_variable_set(:@compute_resource, cr)
    flashed_assertions = proc do |message|
      assert_includes message, 'could not be removed', 'the flash names what failed'
      refute_includes message, '%', 'the raw wire words never ride the flash — printable, percent-free'
      refute_includes message, "\n", 'nor with the raw control characters'
      true
    end
    controller.expects(:error).with(&flashed_assertions)
    controller.expects(:redirect_to).with(SHOW_PATH)

    controller.destroy
  end

  def test_a_machine_the_endpoint_does_not_answer_is_not_found
    controller = controller_for
    cr = stub('cr')
    cr.expects(:remove_vm_checkpoint).with(VM_UUID, CP_ID).raises(ActiveRecord::RecordNotFound)
    controller.instance_variable_set(:@compute_resource, cr)
    controller.expects(:not_found)

    controller.destroy
  end

  def test_a_non_hyperv_compute_resource_answers_not_found
    controller = controller_for
    other_cr = stub('other_cr')
    scope = stub('scope')
    scope.stubs(:find).with(7).returns(other_cr)
    ComputeResource.stubs(:authorized).returns(scope)
    controller.expects(:not_found).once

    controller.send(:find_compute_resource)
  end

  def test_an_identifier_the_door_refused_is_not_found_not_a_server_error
    controller = controller_for
    cr = stub('cr')
    cr.expects(:remove_vm_checkpoint).raises(ForemanHyperv::UnsafeIdentifier.new('not a guid'))
    controller.instance_variable_set(:@compute_resource, cr)
    controller.expects(:not_found)

    controller.destroy
  end

  def test_create_borrows_create_permission_and_redirects
    controller = controller_for(action: 'create')
    controller.params[:checkpoint_name] = 'before-patch'
    assert_equal 'create_compute_resources_vms', controller.current_permission

    cr = stub('cr', name: 'hv-cr')
    cr.expects(:create_vm_checkpoint).with(VM_UUID, name: 'before-patch').returns(stub('vm', name: 'web1'))
    controller.instance_variable_set(:@compute_resource, cr)
    controller.expects(:success).with { |msg| msg.include?('web1') && msg.include?('created') }
    controller.expects(:redirect_to).with(SHOW_PATH)

    controller.create
  end

  def test_revert_borrows_power_permission_and_redirects
    controller = controller_for(action: 'revert')
    assert_equal 'power_compute_resources_vms', controller.current_permission
    assert_equal({ controller: 'compute_resources_vms', action: 'power' },
                 controller.send(:path_to_authenticate))

    cr = stub('cr', name: 'hv-cr')
    cr.expects(:revert_vm_checkpoint).with(VM_UUID, CP_ID).returns(stub('vm', name: 'web1'))
    controller.instance_variable_set(:@compute_resource, cr)
    controller.expects(:success).with { |msg| msg.include?('web1') && msg.include?('reverted') }
    controller.expects(:redirect_to).with(SHOW_PATH)

    controller.revert
  end
end
