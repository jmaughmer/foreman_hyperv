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
end
