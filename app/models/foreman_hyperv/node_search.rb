# frozen_string_literal: true

module ForemanHyperv
  # Asks the other cluster nodes for a machine that the endpoint and the cluster roles do not name:
  # it is not clustered, or the role read failed. Included into Hyperv.
  module NodeSearch
    NODE_SEARCH_UNFINISHED =
      N_('Refusing to treat virtual machine %{uuid} as deleted: %{nodes} did not answer, so the machine ' \
         'may still be there. Nothing was changed. Try again when every node answers. If a node is gone ' \
         'for good, disassociate the host from the compute resource before you delete it.')

    private

    # The machine, or nil. The nodes that did not answer are kept for refuse_unfinished_search!.
    def vm_on_another_node(uuid)
      ForemanHyperv::InputValidation.validate_id!(uuid)
      @silent_nodes = []
      names = searchable_node_names
      if names.nil?
        @silent_nodes = [_('the cluster')]
        return nil
      end

      answers = NodeFanOut.new(self).read(names, prepare: method(:open_node_route)) { |route| vm_at(route, uuid) }
      silent = answers.select(&:error).each { |answer| log_silent_node(answer) }
      found = answers.find(&:value)
      if found
        cache_cluster_route(uuid, found.node)
        return found.value
      end

      @silent_nodes = silent.map(&:node)
      nil
    end

    def refuse_unfinished_search!(uuid)
      return if @silent_nodes.blank?

      raise ForemanHyperv::OperationRefused.new(NODE_SEARCH_UNFINISHED, uuid: sanitize_text(uuid),
                                                                        nodes: sanitize_text(@silent_nodes.join(', ')))
    end

    # nil means that the endpoint could not say which nodes there are.
    def searchable_node_names
      clustered = client.supports_clusters?
      return [] if clustered == false

      cluster_node_names if clustered
    end

    def open_node_route(node)
      node_routing.resolve(node, order: %i[override discovery]).tap(&:client)
    end

    def vm_at(route, uuid)
      route.client.servers.get(uuid, computer_name: route.identity_host)
    rescue Fog::Errors::NotFound
      nil
    end

    def log_silent_node(answer)
      logger.warn "Hyper-V node #{answer.node} of #{name} did not answer the machine search: #{answer.error.class}"
    end
  end
end
