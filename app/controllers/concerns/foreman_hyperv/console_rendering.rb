# frozen_string_literal: true

require 'base64'

module ForemanHyperv
  module ConsoleRendering
    def console
      return super unless @console.is_a?(Hash) && @console[:type] == ForemanHyperv::ConsoleDescriptor::DISPLAY_TYPE

      render 'hosts/console/hyperv'
    end
  end
end
