# frozen_string_literal: true

module Api
  module V2
    # Authorization for the plugin's member routes; prepended so core's
    # action_permission stays intact.
    module ComputeResourcesControllerHyperv
      # Named door: same-name re-registration would replace core's callback globally.
      def find_resource_for_switch_hosts
        find_resource
      end

      def find_resource_for_scvmm_fabric
        find_resource
      end

      def find_resource_for_console_vm
        find_resource
      end

      def action_permission
        return :console if params[:action].to_s == 'console_vm'
        return :view if %w[switch_hosts scvmm_fabric].include?(params[:action].to_s)

        super
      end

      def controller_permission
        return 'compute_resources_vms' if params[:action].to_s == 'console_vm'

        super
      end
    end
  end
end
