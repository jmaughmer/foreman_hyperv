# frozen_string_literal: true

module ForemanHyperv
  # The scvmm_fabric action bolted onto core's compute-resources controller via
  # include; authorization rides the prepended Hyperv module. The api block
  # rides the method itself (Apipie's Concern copies it onto every controller
  # that includes this one — the SwitchHostsAction note, verbatim). A resource
  # that is not an SCVMM-mode Hyper-V compute resource — another provider, or
  # this provider in direct mode — is answered the wrong request it is (422),
  # and a fabric read that fails is a 422 too: never a 500.
  module ScvmmFabricAction
    extend Apipie::DSL::Concern
    extend ActiveSupport::Concern

    included do
      before_action :find_resource_for_scvmm_fabric, only: [:scvmm_fabric]
    end

    api :GET, '/compute_resources/:id/scvmm_fabric',
        N_('Read the SCVMM fabric — clusters, hosts, clouds, networks, pools, templates — ' \
           'of an SCVMM-managed Hyper-V compute resource')
    param :id, :number, desc: N_('ID of a compute resource')
    param :fresh, :bool,
          desc: N_('Read the fabric live instead of riding the cached answer.'),
          allow_nil: true

    def scvmm_fabric
      unless @compute_resource.is_a?(ForemanHyperv::Hyperv) && @compute_resource.scvmm_management?
        render_error :custom_error, status: :unprocessable_entity, locals: { message: scvmm_fabric_refusal }
        return
      end

      return unless read_scvmm_fabric

      render :scvmm_fabric, layout: false
    end

    private

    # The fabric, or nil when the read failed — and a failed read renders the
    # 422 itself, so the caller renders nothing over it. A fabric that did not
    # answer is the wrong request answered, never a 500 mid-render.
    def read_scvmm_fabric
      @scvmm_fabric = @compute_resource.scvmm_fabric(fresh: Foreman::Cast.to_bool(params[:fresh]))
    rescue StandardError => e
      # The sanitized first line of the message rides beside the class: the
      # operator reads the reason in the log, and a stray % or control
      # character never joins it.
      detail = ForemanHyperv::Text.sanitize(e.message.to_s.lines.first.to_s)
      Rails.logger.warn "The SCVMM fabric for #{@compute_resource.name} could not be read: " \
                        "#{e.class}: #{detail}"
      message = format(_('%{name} did not answer its SCVMM fabric.'), name: @compute_resource.name)
      render_error :custom_error, status: :unprocessable_entity, locals: { message: message }
      nil
    end

    # Two honest refusals: another provider's resource, and this provider's
    # resource wearing the direct mode the fabric does not exist in.
    def scvmm_fabric_refusal
      return format(_('%{name} is not a Hyper-V compute resource.'), name: @compute_resource.name) \
        unless @compute_resource.is_a?(ForemanHyperv::Hyperv)

      format(_('%{name} is a Hyper-V compute resource in direct mode: the SCVMM fabric ' \
               'exists only when its management mode is scvmm.'), name: @compute_resource.name)
    end
  end
end
