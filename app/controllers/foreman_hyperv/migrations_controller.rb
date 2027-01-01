# frozen_string_literal: true

module ForemanHyperv
  # Live migration on the machine page, using the machine power permission.
  class MigrationsController < ApplicationController
    before_action :find_compute_resource

    def create
      ForemanHyperv::InputValidation.validate_id!(params[:id])
      if params[:destination_host].blank?
        raise ForemanHyperv::OperationRefused, _('A destination host is required for migration.')
      end

      if defined?(::ForemanTasks)
        ::ForemanTasks.async_task(ForemanHyperv::VMMigrate, @compute_resource.id,
                                  params[:id], params[:destination_host],
                                  params[:placement_path].presence)
        success format(_('Migration to %{host} was queued.'),
                       host: ForemanHyperv::Text.sanitize(params[:destination_host]))
      else
        vm = @compute_resource.migrate_vm(params[:id], destination_host: params[:destination_host],
                                                       path: params[:placement_path])
        success format(_('%{vm} was migrated.'), vm: vm.name)
      end
      redirect_to_machine
    rescue ActiveRecord::RecordNotFound, ForemanHyperv::UnsafeIdentifier
      not_found
    rescue StandardError => e
      error format(_('The virtual machine could not be migrated: %{message}'),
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
