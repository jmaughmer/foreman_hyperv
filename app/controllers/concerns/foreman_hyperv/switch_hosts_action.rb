# frozen_string_literal: true

module ForemanHyperv
  # The switch_hosts action bolted onto core's compute-resources controller
  # via include; authorization rides the prepended Hyperv module. The api
  # block rides the method itself: Apipie's Concern captures it on definition
  # and copies it onto every controller that includes this one, so it must
  # not sit in an included block — and ActiveSupport::Concern is extended
  # AFTER Apipie so its zero-arg `included` serves the block below while
  # delegating the one-arg include hook to Apipie's transfer.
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
                       message: format(_('%<name>s is not a Hyper-V compute resource.'), name: @compute_resource.name)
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
                       message: format(_('%<name>s is an SCVMM-managed compute resource: the switch map answers ' \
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
