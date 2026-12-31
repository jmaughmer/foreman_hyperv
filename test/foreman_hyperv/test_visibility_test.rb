# frozen_string_literal: true

require 'test_helper'
require 'active_support/test_case'

# Minitest runs public methods only. A test written below `private` never runs
# and never fails, so the whole suite is checked for one.
class TestVisibilityTest < ActiveSupport::TestCase
  def test_no_test_method_is_private
    hidden = Minitest::Runnable.runnables.flat_map do |suite|
      methods = suite.private_instance_methods(false) + suite.protected_instance_methods(false)
      methods.grep(/\Atest_/).map { |name| "#{suite}##{name}" }
    end

    assert_empty hidden, 'move these above `private`'
  end
end
