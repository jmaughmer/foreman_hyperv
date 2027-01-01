# frozen_string_literal: true

module ForemanHyperv
  # Operator-controlled DVD media changes, using the machine power permission.
  class DvdDrivesController < ApplicationController
    before_action :find_compute_resource

    def attach
      vm = @compute_resource.attach_vm_iso(params[:id], params[:iso_path])
      success format(_('DVD media was attached to %{vm}.'), vm: vm.name)
      redirect_to_machine
    rescue ActiveRecord::RecordNotFound, ForemanHyperv::UnsafeIdentifier
      not_found
    rescue StandardError => e
      error format(_('DVD media could not be attached: %{message}'),
                   message: ForemanHyperv::Text.sanitize(e.message))
      redirect_to_machine
    end

    def eject
      vm = @compute_resource.eject_vm_iso(params[:id])
      success format(_('DVD media was ejected from %{vm}.'), vm: vm.name)
      redirect_to_machine
    rescue ActiveRecord::RecordNotFound, ForemanHyperv::UnsafeIdentifier
      not_found
    rescue StandardError => e
      error format(_('DVD media could not be ejected: %{message}'),
                   message: ForemanHyperv::Text.sanitize(e.message))
      redirect_to_machine
    end

    private

    def controller_permission
      'compute_resources_vms'
    end

    def action_permission
      'power'
    end

    def path_to_authenticate
      { controller: 'compute_resources_vms', action: action_permission }
    end

    def find_compute_resource
      @compute_resource = ComputeResource.authorized(current_permission).find(params[:compute_resource_id])
      not_found unless @compute_resource.is_a?(ForemanHyperv::Hyperv)
    rescue ActiveRecord::RecordNotFound
      not_found
    end

    def redirect_to_machine
      redirect_to compute_resource_vm_path(compute_resource_id: params[:compute_resource_id], id: params[:id])
    end
  end
end
