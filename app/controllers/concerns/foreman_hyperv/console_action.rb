# frozen_string_literal: true

module ForemanHyperv
  # Adds the VM console endpoint to core's compute resources controller. The
  # resource and VM lookups are answered as client errors rather than 500s.
  module ConsoleAction
    extend Apipie::DSL::Concern
    extend ActiveSupport::Concern

    included do
      before_action :find_resource_for_console_vm, only: [:console_vm]
    end

    api :GET, '/compute_resources/:id/available_virtual_machines/:vm_id/console',
        N_('Read VMConnect console connection details for a running Hyper-V virtual machine')
    param :id, :identifier, required: true, desc: N_('ID or name of a compute resource')
    param :vm_id, String, required: true, desc: N_('ID of a virtual machine')

    def console_vm
      unless @compute_resource.is_a?(ForemanHyperv::Hyperv)
        render_error :custom_error, status: :unprocessable_entity,
                                    locals: { message: console_resource_refusal }
        return
      end

      render json: @compute_resource.console(params[:vm_id])
    rescue ActiveRecord::RecordNotFound, Fog::Errors::NotFound, ForemanHyperv::UnsafeIdentifier
      render_error :custom_error, status: :not_found, locals: { message: console_vm_not_found_message }
    rescue ForemanHyperv::OperationRefused => e
      render_error :custom_error,
                   status: :unprocessable_entity,
                   locals: { message: ForemanHyperv::Text.sanitize(e.message) }
    rescue StandardError => e
      if vm_missing_ps_error?(e)
        render_error :custom_error, status: :not_found, locals: { message: console_vm_not_found_message }
        return
      end

      detail = ForemanHyperv::Text.sanitize(e.message.to_s.lines.first.to_s)
      Rails.logger.warn "The console for #{@compute_resource.name} could not be read: #{e.class}: #{detail}"
      message = format(_('%{name} did not answer the console request: %{detail}'),
                       name: @compute_resource.name, detail: detail)
      render_error :custom_error, status: :unprocessable_entity, locals: { message: message }
    end

    private

    def console_resource_refusal
      format(_('%{name} is not a Hyper-V compute resource.'), name: @compute_resource.name)
    end

    def console_vm_not_found_message
      format(_('Virtual machine %{vm_id} was not found on %{name}.'),
             vm_id: ForemanHyperv::Text.sanitize(params[:vm_id].to_s), name: @compute_resource.name)
    end

    def vm_missing_ps_error?(error)
      defined?(Fog::Hyperv::Errors::PSError) &&
        error.is_a?(Fog::Hyperv::Errors::PSError) &&
        error.message.to_s.match?(/Hyper-V was unable to find a virtual machine/i)
    end
  end
end
