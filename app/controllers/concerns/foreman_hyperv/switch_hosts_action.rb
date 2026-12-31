# frozen_string_literal: true

module ForemanHyperv
  # Adds switch_hosts to core's compute resources controller. The api block must stay on the
  # method: Apipie copies it to each controller that includes this. ActiveSupport::Concern is
  # extended after Apipie, so both include hooks run.
  module SwitchHostsAction
    extend Apipie::DSL::Concern
    extend ActiveSupport::Concern

    included do
      before_action :find_resource_for_switch_hosts, only: [:switch_hosts]
    end

    api :GET, '/compute_resources/:id/switch_hosts',
        N_('List the virtual-switch names each node of a Hyper-V compute resource answers')
    param :id, :number, desc: N_('ID of a compute resource')
    param :cluster_name, String, desc: N_('Optional name of the cluster whose nodes to map. ' \
                                          'A stand-alone resource, and a clustered one asked without this, ' \
                                          'answer their endpoint alone.'),
                                 allow_blank: true
    def switch_hosts
      unless @compute_resource.is_a?(ForemanHyperv::Hyperv)
        render_error :custom_error,
                     status: :unprocessable_entity,
                     locals: {
                       message: format(_('%{name} is not a Hyper-V compute resource.'), name: @compute_resource.name)
                     }
        return
      end

      # The SCVMM mode's nodes are not addressed for the direct switch map:
      # the resource places its machines through the SCVMM server, and its
      # fabric answers the host list — the map refuses 422, never an empty walk.
      if @compute_resource.scvmm_management?
        render_error :custom_error,
                     status: :unprocessable_entity,
                     locals: {
                       message: format(_('%{name} is an SCVMM-managed compute resource: the switch map answers ' \
                                         'direct-mode nodes, and an SCVMM resource places its machines through the ' \
                                         'SCVMM server — its fabric answers the host list.'),
                                       name: @compute_resource.name)
                     }
        return
      end

      @switch_hosts = @compute_resource.switch_hosts_map(params[:cluster_name].presence)
      @endpoint_switches = @compute_resource.endpoint_switch_list
      render :switch_hosts, layout: false
    end
  end
end
