# frozen_string_literal: true

module ForemanHyperv
  module ConsoleRendering
    def console
      return super unless @console.is_a?(Hash) && @console[:type] == ForemanHyperv::ConsoleDescriptor::DISPLAY_TYPE

      if respond_to?(:params) && params[:download].to_s == '1'
        send_data @console[:rdp],
                  filename: @console[:rdp_filename],
                  type: 'application/x-rdp',
                  disposition: 'attachment'
        return
      end

      render 'hosts/console/hyperv'
    end
  end
end
