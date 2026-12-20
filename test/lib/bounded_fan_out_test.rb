# frozen_string_literal: true

require 'test_helper'

class BoundedFanOutTest < ActiveSupport::TestCase
  def test_answers_keep_the_order_of_the_items
    answers = ForemanHyperv::BoundedFanOut.map([3, 1, 2], limit: 2) { |item, index| [item * 10, index] }

    assert_equal [[30, 0], [10, 1], [20, 2]], answers
  end

  def test_no_items_run_nothing
    assert_empty ForemanHyperv::BoundedFanOut.map([], limit: 2) { flunk }
  end

  def test_an_error_the_block_does_not_rescue_reaches_the_caller
    assert_raises(ArgumentError) do
      ForemanHyperv::BoundedFanOut.map([2], limit: 1) { |item, _index| raise ArgumentError, 'boom' if item == 2 }
    end
  end
end
