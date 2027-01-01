# frozen_string_literal: true

module ForemanHyperv
  # Adds scvmm_fabric to core's compute resources controller. A resource that is not in SCVMM
  # mode, and a failed read, answer 422. The api block must stay on the method: Apipie copies it
  # to each controller that includes this.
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
          desc: N_('Read the fabric live instead of from the cache.'),
          allow_nil: true
    param :sections, String,
          desc: N_('Comma-separated fabric sections to return.'),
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
      fresh = Foreman::Cast.to_bool(params[:fresh])
      sections = requested_scvmm_fabric_sections
      @scvmm_fabric = if sections && !fresh
                        sections.index_with { |section| @compute_resource.scvmm_fabric_section(section) }
                      else
                        fabric = @compute_resource.scvmm_fabric(fresh: fresh)
                        sections ? fabric.slice(*sections) : fabric
                      end
    rescue StandardError => e
      detail = ForemanHyperv::Text.sanitize(e.message.to_s.lines.first.to_s)
      Rails.logger.warn "The SCVMM fabric for #{@compute_resource.name} could not be read: " \
                        "#{e.class}: #{detail}"
      message = format(_('%{name} did not answer its SCVMM fabric.'), name: @compute_resource.name)
      render_error :custom_error, status: :unprocessable_entity, locals: { message: message }
      nil
    end

    # The requested sections, or nil for the full fabric. Unknown names are
    # ignored so a stale client cannot ask for an unexpected key.
    def requested_scvmm_fabric_sections
      return if params[:sections].blank?

      allowed = Fog::Hyperv::Utils::Scvmm::SECTIONS.map(&:to_s)
      requested = params[:sections].to_s.split(',').map(&:strip).reject(&:empty?).map(&:to_sym)
      requested.select { |section| allowed.include?(section.to_s) }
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
