# frozen_string_literal: true

module ForemanHyperv
  # Marks PowerManager::Virt's constructor as the power window — the
  # contract lives in PowerWindow. The flag's ensure restores the previous
  # value even when the timeout's non-rescuable signal unwinds through the
  # constructor.
  #
  # The power mutations land on the fog model (default_action -> vm.send),
  # bypassing the resource's save surface — so the status window invalidates
  # here: after every mutating action the cached snapshot no longer speaks.
  # The read-only actions (status/state) carry their own live read and never
  # reach default_action.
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
      resource.invalidate_scvmm_power_window if resource.respond_to?(:invalidate_scvmm_power_window)
    end
  end
end
