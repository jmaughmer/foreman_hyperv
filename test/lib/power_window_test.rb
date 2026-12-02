# frozen_string_literal: true

require 'test_helper'

# Core's PowerManager::Virt constructor wraps find_vm_by_uuid in a hard
# 15-second Timeout with no class argument: the timeout's signal is
# non-rescuable, so the window flag's restoration must run through an ensure,
# not a rescue. Only inside this span may the finder answer a lazy stand-in;
# every caller outside it must get the real read, so the flag leaking past the
# constructor would silently make every finder lazy — the flag's correctness
# is the whole contract.
class PowerWindowTest < ActiveSupport::TestCase
  def teardown
    ActiveSupport::IsolatedExecutionState[ForemanHyperv::PowerWindow::KEY] = nil
  end

  def test_the_flag_marks_only_the_open_span
    refute ForemanHyperv::PowerWindow.open?

    inside = nil
    result = ForemanHyperv::PowerWindow.open do
      inside = ForemanHyperv::PowerWindow.open?
      :answered
    end

    assert inside, 'inside the window the finder is allowed its lazy stand-in'
    assert_equal :answered, result, 'the window returns what the block answered'
    refute ForemanHyperv::PowerWindow.open?, 'the window closed: the next finder reads for real'
  end

  def test_the_flag_is_restored_when_the_span_raises
    assert_raises(RuntimeError) do
      ForemanHyperv::PowerWindow.open { raise RuntimeError, 'the signal that unwinds the constructor' }
    end

    refute ForemanHyperv::PowerWindow.open?,
           'the ensure restores whatever unwinds: a leaked window makes every later finder lazy'
  end

  def test_a_nested_window_closing_leaves_the_outer_span_open
    ForemanHyperv::PowerWindow.open do
      ForemanHyperv::PowerWindow.open { nil }

      assert ForemanHyperv::PowerWindow.open?,
             'the inner span restores the previous value, not the closed flag'
    end

    refute ForemanHyperv::PowerWindow.open?
  end

  def test_the_power_constructor_carries_the_window
    skip 'core PowerManager::Virt is not defined in this boot' unless defined?(PowerManager::Virt)

    assert_includes PowerManager::Virt.ancestors, ForemanHyperv::PowerManagerVirtExtension,
                    'the engine must prepend the extension in config.to_prepare'
  end
end
