# frozen_string_literal: true

module ForemanHyperv
  # Marks the constructor of PowerManager::Virt as the power window (see PowerWindow). A power
  # action calls the fog model directly, so the cached power states are dropped here after each
  # one.
  module PowerManagerVirtExtension
    def initialize(*args, **kwargs, &block)
      ForemanHyperv::PowerWindow.open { super }
    end

    def default_action(action)
      result = super
      invalidate_power_window
      result
    end

    private

    def invalidate_power_window
      resource = host&.compute_resource
      resource.invalidate_power_window if resource.respond_to?(:invalidate_power_window)
    end
  end
end
