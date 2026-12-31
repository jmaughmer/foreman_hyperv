# frozen_string_literal: true

module ForemanHyperv
  # Checkpoint create, revert, and delete actions on the machine page. They borrow the
  # compute_resources_vms create, power, and destroy permissions.
  class CheckpointsController < ApplicationController
    before_action :find_compute_resource

    def create
      vm = @compute_resource.create_vm_checkpoint(params[:id], name: params[:checkpoint_name])
      success format(_('A checkpoint was created for %{vm}.'), vm: vm.name)
      redirect_to_machine
    rescue ActiveRecord::RecordNotFound, ForemanHyperv::UnsafeIdentifier
      not_found
    rescue StandardError => e
      error format(_('The checkpoint could not be created: %{message}'),
                   message: ForemanHyperv::Text.sanitize(e.message))
      redirect_to_machine
    end

    def revert
      vm = @compute_resource.revert_vm_checkpoint(params[:id], params[:checkpoint_id])
      success format(_('%{vm} was reverted to the checkpoint.'), vm: vm.name)
      redirect_to_machine
    rescue ActiveRecord::RecordNotFound, ForemanHyperv::UnsafeIdentifier
      not_found
    rescue StandardError => e
      error format(_('The checkpoint could not be reverted: %{message}'),
                   message: ForemanHyperv::Text.sanitize(e.message))
      redirect_to_machine
    end

    def destroy
      vm = @compute_resource.remove_vm_checkpoint(params[:id], params[:checkpoint_id])
      success format(_('The checkpoint was removed from %{vm}.'), vm: vm.name)
      redirect_to_machine
    rescue ActiveRecord::RecordNotFound, ForemanHyperv::UnsafeIdentifier
      not_found
    rescue StandardError => e
      error format(_('The checkpoint could not be removed: %{message}'),
                   message: ForemanHyperv::Text.sanitize(e.message))
      redirect_to_machine
    end

    private

    def controller_permission
      'compute_resources_vms'
    end

    def action_permission
      case params[:action].to_s
      when 'revert' then 'power'
      else super
      end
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
