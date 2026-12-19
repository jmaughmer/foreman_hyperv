# frozen_string_literal: true

require 'test_helper'

# A refused refresh must give its lock back, or the next caller waits for the
# lock to expire before it can try again.
class BackgroundReadTest < ActiveSupport::TestCase
  def test_a_full_pool_refuses_and_releases_the_lock
    pool = stub('pool')
    pool.stubs(:post).raises(Concurrent::RejectedExecutionError)
    ForemanHyperv::BackgroundRead.stubs(:pool).returns(pool)
    Rails.cache.stubs(:write).returns(true)
    Rails.cache.expects(:delete).with('background-read-test').once

    refute(ForemanHyperv::BackgroundRead.start('background-read-test', 1) { flunk 'the work must not run' })
  end
end
