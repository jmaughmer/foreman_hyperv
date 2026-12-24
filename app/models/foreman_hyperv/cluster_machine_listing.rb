# frozen_string_literal: true

module ForemanHyperv
  # Internal fan-out implementation behind ListingPipeline#machines.
  class ClusterMachineListing
    MAX_CONCURRENT_NODE_READS = 8

    def initialize(compute_resource, nodes: nil, rows: nil)
      @cr = compute_resource
      @nodes_reader = nodes
      @rows_reader = rows
      @dropped_nodes = []
    end

    def call(filters = {})
      @dropped_nodes = []
      names = node_names
      if names.nil?
        @cr.unreachable_cluster_computers = :unreadable
        return result(endpoint_vms(filters), :unreadable)
      end

      seen = {}
      rows = []
      yield_sources(names, filters) do |vms|
        vms.each do |vm|
          id = vm.id.to_s.downcase
          row_key = id.presence || :"unnamed-#{rows.size}"
          next if seen[row_key]

          seen[row_key] = true
          rows << vm
        end
      end
      result(rows, @dropped_nodes.uniq)
    end

    private

    def result(rows, dropped_nodes)
      ListingPipeline::Result.new(rows: rows, dropped_nodes: dropped_nodes)
    end

    def endpoint_vms(filters)
      raw = filters.empty? ? pipelined_rows : nil
      raw = @cr.client.servers.all(filters) if raw.nil?
      Array(raw).flatten.compact
    end

    def pipelined_rows
      return nil unless @rows_reader

      raw = ForemanHyperv::LaneTake.take(@cr.name, 'rows read', 're-reading the endpoint live') do
        @rows_reader.call
      end
      return nil if raw.nil?

      # Rehydrate on the request client after the hop client has closed.
      @cr.client.servers.load(raw)
    end

    def node_names
      @node_names ||= begin
        raw = pipelined_nodes || live_cluster_nodes
        Array(raw).map { |node| node.to_s.strip }.reject(&:empty?).presence
      end
    end

    def pipelined_nodes
      return nil unless @nodes_reader

      ForemanHyperv::LaneTake.take(@cr.name, 'node read', 're-reading the cluster nodes live') do
        @nodes_reader.call
      end
    end

    def live_cluster_nodes
      Array(@cr.client.cluster_nodes.all).map { |node| node.name.to_s.strip }
    rescue StandardError => e
      Rails.logger.warn "Hyper-V cluster node list for #{@cr.name} could not be read: " \
                        "#{e.class}: #{e.message.to_s.lines.first.to_s.strip}"
      nil
    end

    def yield_sources(names, filters)
      answers = read_concurrently(sources_for(names, filters))
      raise answers.first[:error] if answers.first[:error]

      answers.each { |answer| yield answer[:vms] }
    end

    def sources_for(names, filters)
      sources = [{ node: nil, read: -> { endpoint_vms(filters) } }]
      names.each do |node|
        next if @cr.endpoint_serves_node?(node)

        begin
          node_client = @cr.client_for_node(node)
        rescue StandardError => e
          @dropped_nodes << node.to_s
          log_node_failure(node, e)
          next
        end
        sources << { node: node, read: -> { Array(node_client.servers.all(filters)).flatten.compact } }
      end
      sources
    end

    def read_concurrently(sources)
      answers = BoundedFanOut.map(sources, limit: MAX_CONCURRENT_NODE_READS) do |source, index|
        { vms: source[:read].call }
      rescue StandardError => e
        next { error: e } if index.zero?

        log_node_failure(source[:node], e)
        { vms: [], missing: source[:node].to_s }
      end
      @dropped_nodes.concat(answers.filter_map { |answer| answer[:missing] })
      answers
    end

    def log_node_failure(node, error)
      Rails.logger.warn "Hyper-V node #{node} of cluster #{@cr.name} did not answer the " \
                        "instance listing: #{error.class}: #{error.message.to_s.lines.first.to_s.strip}"
    end
  end
end
