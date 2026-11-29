# frozen_string_literal: true

module ForemanHyperv
  # The switch_hosts action bolted onto core's compute-resources controller
  # via include; authorization rides the prepended Hyperv module.
  module SwitchHostsAction
    extend ActiveSupport::Concern
    extend Apipie::DSL::Concern if defined?(Apipie::DSL::Concern)

    included do
      before_action :find_resource_for_switch_hosts, only: [:switch_hosts]

      api :GET, '/compute_resources/:id/switch_hosts',
          N_('List the virtual-switch names each node of a Hyper-V compute resource answers')
      param :id, :number, desc: N_('ID of a compute resource')
      param :cluster_name, String, desc: N_('Optional name of the cluster whose nodes to map. ' \
                                            'A stand-alone resource, and a clustered one asked without this, answer their endpoint alone.'),
            allow_blank: true
    end

    def switch_hosts
      unless @compute_resource.is_a?(ForemanHyperv::Hyperv)
        render_error :custom_error,
                     status: :unprocessable_entity,
                     locals: {
                       message: format(_('%<name>s is not a Hyper-V compute resource.'), name: @compute_resource.name)
                     }
        return
      end

      @switch_hosts = @compute_resource.switch_hosts_map(params[:cluster_name].presence)
      @endpoint_switches = @compute_resource.endpoint_switch_list
      render :switch_hosts, layout: false
    end
  end
end
