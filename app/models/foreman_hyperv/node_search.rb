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
      rows = BoundedFanOut.map(other_node_rows, limit: ClusterNodeServers::MAX_CONCURRENT_NODE_READS) do |row, _index|
        row[:silent] ? row : ask_node_for_vm(row, uuid)
      end
      found = rows.find { |row| row[:vm] }
      if found
        cache_cluster_route(uuid, found[:node])
        return found[:vm]
      end

      @silent_nodes = rows.select { |row| row[:silent] }.pluck(:node)
      nil
    end

    def refuse_unfinished_search!(uuid)
      return if @silent_nodes.blank?

      raise ForemanHyperv::OperationRefused.new(NODE_SEARCH_UNFINISHED, uuid: sanitize_text(uuid),
                                                                        nodes: sanitize_text(@silent_nodes.join(', ')))
    end

    # One row per node to ask. Every client is built here, because only one thread may use a client.
    def other_node_rows
      clustered = client.supports_clusters?
      return [] if clustered == false

      names = cluster_node_names if clustered
      return [{ node: _('the cluster'), silent: true }] if names.nil?

      names.reject { |node| endpoint_serves_node?(node) }.map do |node|
        override = node_override(node)
        host = override ? Fog::Hyperv::Utils::HostInput.split_host_port(override).first : discover_node_address(node)
        { node: node, host: host, client: client_for_node(node) }
      rescue StandardError => e
        silent_node_row(node, e)
      end
    end

    def ask_node_for_vm(row, uuid)
      row.merge(vm: row[:client].servers.get(uuid, computer_name: row[:host]))
    rescue Fog::Errors::NotFound
      row
    rescue StandardError => e
      silent_node_row(row[:node], e)
    end

    def silent_node_row(node, error)
      logger.warn "Hyper-V node #{node} of #{name} did not answer the machine search: #{error.class}"
      { node: node, silent: true }
    end
  end
end
