# frozen_string_literal: true

require 'test_helper'

# Foreman sends each power action to the machine by name, so every name must exist.
class HypervPowerActionsTest < ActiveSupport::TestCase
  test 'every power action of Foreman reaches a method of the machine' do
    manager = PowerManager::Virt.allocate
    map = manager.send(:action_map)

    PowerManager::REAL_ACTIONS.each do |action|
      target = map[action.to_sym]
      method = target.is_a?(String) ? target : action
      assert Fog::Hyperv::Compute::Server.public_method_defined?(method), "#{action} calls the missing method #{method}"
    end
  end
end
