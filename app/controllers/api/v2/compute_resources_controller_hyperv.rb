# frozen_string_literal: true

module Api
  module V2
    # Authorization for switch_hosts; prepended so core's action_permission stays intact.
    module ComputeResourcesControllerHyperv
      # Named door: same-name re-registration would replace core's callback globally.
      def find_resource_for_switch_hosts
        find_resource
      end

      def action_permission
        return :view if params[:action].to_s == 'switch_hosts'

        super
      end
    end
  end
end
