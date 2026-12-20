# frozen_string_literal: true

module ForemanHyperv
  # The checkpoint delete button on the VM show page: one route, one action,
  # the compute-resources-VMs destroy permission — no new permission is
  # registered for a route that removes one checkpoint of one machine. CSRF
  # protects it like every browser verb: the delete link rides the UJS token.
  class CheckpointsController < ApplicationController
    before_action :find_compute_resource
    before_action :find_vm

    def destroy
      @compute_resource.remove_vm_checkpoint(params[:id], params[:checkpoint_id])
      success format(_('The checkpoint was removed from %{vm}.'), vm: @vm.name)
      redirect_to compute_resource_vm_path(compute_resource_id: params[:compute_resource_id],
                                           id: @vm.identity)
    rescue StandardError => e
      # The raw wire words can name paths, accounts, and internals the
      # browser must not see: the flash rides the sanitized message only.
      error format(_('The checkpoint could not be removed: %{message}'),
                   message: ForemanHyperv::Text.sanitize(e.message))
      redirect_to compute_resource_vm_path(compute_resource_id: params[:compute_resource_id],
                                           id: params[:id])
    end

    private

    # The permission the route borrows: the action string the authorize
    # filter checks, and the scope the resource lookup filters by — the
    # checkpoint delete IS the machine-destroy permission's scope.
    def controller_permission
      'compute_resources_vms'
    end

    def path_to_authenticate
      { controller: 'compute_resources_vms', action: params[:action] }
    end

    def find_compute_resource
      @compute_resource = ComputeResource.authorized(current_permission).find(params[:compute_resource_id])
      not_found unless @compute_resource.is_a?(ForemanHyperv::Hyperv)
    rescue ActiveRecord::RecordNotFound
      not_found
    end

    def find_vm
      @vm = @compute_resource.find_vm_by_uuid(params[:id])
    rescue ActiveRecord::RecordNotFound, ForemanHyperv::UnsafeIdentifier
      not_found
    end
  end
end
