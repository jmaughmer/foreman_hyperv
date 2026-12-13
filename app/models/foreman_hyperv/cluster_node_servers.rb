# frozen_string_literal: true

module ForemanHyperv
  # The instance list of a clustered compute resource, read across the cluster:
  # Get-VM answers only for the node it ran on, so one read of the cluster's node
  # list (the endpoint's own read is kept, only the other nodes are asked) is
  # joined by machine id against one registration read per node. Reads are live,
  # per call, like the fog collection this replaces. A node that will not answer
  # costs its own rows and nothing else; the ENDPOINT's own refusal is fatal,
  # because answering with the other nodes' rows would print a complete-looking page.
  class ClusterNodeServers
    include Enumerable

    # WinRM caps shells per user; the bound is part of the contract.
    MAX_CONCURRENT_NODE_READS = 8

    # +pipeline+ carries the endpoint-side reads the request already started.
    def initialize(compute_resource, pipeline: nil)
      @cr = compute_resource
      @pipeline = pipeline
    end

    # The union, endpoint node first; the same id reported by more than one node is
    # one row, a machine whose id cannot be read is kept once. Defaults match the
    # fog collection's own: nil must never be forwarded. When the cluster's node
    # list cannot be read the page shows only the endpoint's rows and CANNOT NAME
    # what it is missing.
    def all(filters = {})
      @dropped_nodes = []
      names = node_names
      if names.nil?
        @cr.unreachable_cluster_computers = :unreadable
        return endpoint_vms(filters)
      end

      seen = {}
      rows = []
      yield_sources(names, filters) do |vms|
        vms.each do |vm|
          id = vm.id.to_s.downcase
          key = id.presence || :"unnamed-#{rows.size}"
          next if seen[key]

          seen[key] = true
          rows << vm
        end
      end
      @cr.unreachable_cluster_computers = @dropped_nodes.uniq
      rows
    end

    # Core walks the instance list with .each — the Associate VMs action
    # iterates it directly — and the fog collection this replaces answers
    # that. One read per each: the caller walks once per request, and a
    # live re-read matches every other read here. The core loading hint
    # (eager_loading) never reaches the filters: vms drops it before this
    # class is built, and each passes none.
    def each(&block)
      return enum_for(:each) unless block

      all.each(&block)
      self
    end

    private

    # The plain listing ({}) consumes the speculative endpoint read; a filtered
    # listing re-reads with its filters. A hop that could not compose (or died)
    # is named once and answers nil — the live re-read below is the degradation,
    # and only a failure of THAT read fails the page.
    def endpoint_vms(filters)
      raw = filters.empty? ? pipelined_rows : nil
      raw = @cr.client.servers.all(filters) if raw.nil?
      Array(raw).flatten.compact
    end

    def pipelined_rows
      raw = ForemanHyperv::LaneTake.take(@cr.name, 'rows read', 're-reading the endpoint live') do
        @pipeline&.take_rows
      end
      return nil if raw.nil?

      # The hop's rows cross the future as plain attributes (a lazy collection
      # would load through the closed hop client and open a shell nothing
      # closes); rehydrate them onto the request's own client — the
      # cached_cluster_nodes idiom.
      @cr.client.servers.load(raw)
    end

    # Asked once per listing. A hop that raised is named and re-read live; a
    # live read that cannot answer is the established could-not-read warn and
    # answers nothing — the page keeps the endpoint's rows.
    def node_names
      @node_names ||= begin
        raw = pipelined_nodes || live_cluster_nodes
        Array(raw).map { |node| node.to_s.strip }.reject(&:empty?).presence
      end
    end

    def pipelined_nodes
      ForemanHyperv::LaneTake.take(@cr.name, 'node read', 're-reading the cluster nodes live') { @pipeline&.take_nodes }
    end

    # The live read materialises in the request: plain names cross the
    # boundary, so no fog collection can load lazily through whichever client
    # is current when it is walked.
    def live_cluster_nodes
      Array(@cr.client.cluster_nodes.all).map { |node| node.name.to_s.strip }
    rescue StandardError => e
      Rails.logger.warn "Hyper-V cluster node list for #{@cr.name} could not be read: " \
                        "#{e.class}: #{e.message.to_s.lines.first.to_s.strip}"
      nil
    end

    # Endpoint's own rows first, then every node the endpoint does not speak for.
    # Answers are yielded in source order, so the join never depends on timing.
    def yield_sources(names, filters)
      sources = sources_for(names, filters)
      answers = read_concurrently(sources)
      raise answers.first[:error] if answers.first[:error]

      answers.each { |answer| yield answer[:vms] }
    end

    # A node whose client cannot be composed costs its rows and warns.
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

    # Each thread touches exactly one fog client, so the one-connection-per-client
    # rule holds by construction; the endpoint's refusal is re-raised on the
    # caller's thread, and anything the inner rescue does not cover escapes join.
    def read_concurrently(sources)
      answers = Array.new(sources.size) { { vms: [] } }
      queue = Queue.new
      sources.each_with_index { |source, index| queue << [index, source] }
      workers = [sources.size, MAX_CONCURRENT_NODE_READS].min.times.map do
        Thread.new do
          Rails.application.executor.wrap do
            until (item = ForemanHyperv::QueueDrain.pop(queue)).nil?
              index, source = item
              answers[index] =
                begin
                  { vms: source[:read].call }
                rescue StandardError => e
                  if index.zero?
                    { error: e }
                  else
                    log_node_failure(source[:node], e)
                    { vms: [], missing: source[:node].to_s }
                  end
                end
            end
          end
        end
      end
      workers.each(&:join)
      @dropped_nodes.concat(answers.filter_map { |answer| answer[:missing] })
      answers
    end

    def log_node_failure(node, error)
      Rails.logger.warn "Hyper-V node #{node} of cluster #{@cr.name} did not answer the " \
                        "instance listing: #{error.class}: #{error.message.to_s.lines.first.to_s.strip}"
    end
  end
end
