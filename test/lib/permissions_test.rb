# frozen_string_literal: true

require 'test_helper'

# An action that no permission names is open to administrators only.
class HypervPermissionsTest < ActiveSupport::TestCase
  test 'whoever may view a compute resource may read its switches and its SCVMM fabric' do
    actions = Foreman::AccessControl.allowed_actions(:view_compute_resources)

    %w[switch_hosts scvmm_fabric].each do |action|
      assert_equal 1, actions.count("api/v2/compute_resources/#{action}"), action
    end
  end

  test 'the console action belongs to the VM permission rather than the resource view permission' do
    action = 'api/v2/compute_resources/console_vm'

    assert_equal 1, Foreman::AccessControl.allowed_actions(:console_compute_resources_vms).count(action)
    assert_equal 0, Foreman::AccessControl.allowed_actions(:view_compute_resources).count(action)
  end

  test 'the machine page actions belong to the VM permission that their controller checks' do
    { create_compute_resources_vms: %w[checkpoints/create],
      destroy_compute_resources_vms: %w[checkpoints/destroy],
      power_compute_resources_vms: %w[checkpoints/revert dvd_drives/attach dvd_drives/eject migrations/create] }
      .each do |permission, pages|
        allowed = Foreman::AccessControl.allowed_actions(permission)
        ours = allowed.grep(%r{\Aforeman_hyperv/}).map { |page| page.delete_prefix('foreman_hyperv/') }

        assert_equal pages, ours.sort
        pages.each do |page|
          controller_name, action = page.split('/')
          controller = "foreman_hyperv/#{controller_name}_controller".classify.constantize.new
          controller.stubs(:params).returns({ action: action })
          checked = controller.send(:path_to_authenticate)

          assert_includes allowed, checked.values_at(:controller, :action).join('/'), page
        end
      end
  end

  # A new page must get a permission, or a check of its own and a place in this list.
  # The boot disk pull checks the nonce in its address.
  SELF_CHECKED = %w[foreman_hyperv/bootdisk_pulls/show].freeze

  test 'every page of the plugin has a permission, except those that check access themselves' do
    pages = Rails.application.routes.routes.map { |route| route.defaults.values_at(:controller, :action).join('/') }
    pages = pages.uniq.select { |page| page.start_with?('foreman_hyperv/') }
    permitted = Foreman::AccessControl.permissions.flat_map(&:actions)

    assert_equal SELF_CHECKED, (pages - permitted).sort
  end

  test 'the settings of a compute resource, with the key passphrase, stay out of the audit log' do
    assert_includes ForemanHyperv::Hyperv.non_audited_columns, 'attrs'
  end
end
