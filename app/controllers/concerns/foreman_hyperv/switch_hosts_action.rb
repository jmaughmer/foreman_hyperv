# frozen_string_literal: true

module ForemanHyperv
  # The switch_hosts action bolted onto core's compute-resources controller by
  # the engine's to_prepare, via `include` (not class_eval, so the action and
  # its Apipie docs load as a normal concern file). The authorization half and
  # the named find_resource door ride the prepended
  # Api::V2::ComputeResourcesControllerHyperv module; this module carries only
  # the action, its filter and its Apipie metadata.
  #
  # Extending Apipie::DSL::Concern makes the class-level `api`/`param` DSL
  # callable from the `included do` block in the including controller's
  # context; it is guarded because the constant only exists once apipie has
  # been loaded.
  module SwitchHostsAction
    extend ActiveSupport::Concern
    extend Apipie::DSL::Concern if defined?(Apipie::DSL::Concern)

    included do
      # Named door, not find_resource itself — registering the same filter
      # name twice with different options REPLACES core's callback and
      # nil-ops every other action (the module documents the measured 500).
      before_action :find_resource_for_switch_hosts, only: [:switch_hosts]

      api :GET, '/compute_resources/:id/switch_hosts',
          N_('List the virtual-switch names each node of a Hyper-V compute resource answers')
      param :id, :number, desc: N_('ID of a compute resource')
      param :cluster_name, String, desc: N_('Optional name of the cluster whose nodes to map. ' \
                                            'A stand-alone resource, and a clustered one asked without this, answer their endpoint alone.'),
            allow_blank: true
    end

    def switch_hosts
      # The route sits on core's controller, so every compute resource
      # core lists can be asked — but the answers live on this provider
      # alone. A VMware resource asked for switch hosts is a wrong
      # request, not a crash: the bare switch_hosts_map used to answer it
      # with a NoMethodError 500.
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
      # layout: false — this payload is one object's map, not a
      # collection; core's index layout belongs to the paginated actions.
      render :switch_hosts, layout: false
    end
  end
end
