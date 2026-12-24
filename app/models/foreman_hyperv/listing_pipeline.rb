# frozen_string_literal: true

module ForemanHyperv
  # Coordinates the endpoint reads for one listing. The public machine seam
  # hides the probe, node, row, and role lanes from its callers.
  class ListingPipeline
    Result = Struct.new(:rows, :dropped_nodes, keyword_init: true)

    # One hop's answer or error, delivered to whichever consumer takes it.
    class Future
      def initialize
        @queue = Queue.new
        @answered = false
      end

      def complete(value)
        @answered = true
        @queue << [:ok, value]
      end

      def fail_with(error)
        @answered = true
        @queue << [:error, error]
      end

      def completed?
        @answered == true
      end

      # Every hop client carries the WinRM waits, so the pop is bounded by the
      # transport contract rather than by a second timeout policy.
      def value
        kind, payload = @queue.pop
        raise payload if kind == :error

        payload
      end
    end

    def self.start(compute_resource, verdict: nil, &role_reader)
      new(compute_resource, verdict: verdict, &role_reader)
    rescue StandardError => e
      Rails.logger.warn "Hyper-V listing pipeline for #{compute_resource.name} could not start: " \
                        "#{e.class}: #{e.message.to_s.lines.first.to_s.strip}"
      nil
    end

    def initialize(compute_resource, verdict: nil, &role_reader)
      @compute_resource = compute_resource
      @verdict = verdict
      @role_reader = role_reader
      @role_mutex = Mutex.new
      @role_slot = nil
      @probe = take_slot(Future.new)
      @nodes = take_slot(Future.new)
      @rows = take_slot(Future.new)

      case verdict
      when true
        settle_unstarted(@probe)
        start_nodes_hop
      when false
        settle_unstarted(@probe)
        settle_unstarted(@nodes)
        settle_unstarted(@rows)
      else
        start_cold_probe_hop
      end
    end

    # The complete machine listing: rows plus the nodes that could not answer.
    def machines(filters = {})
      build = lambda do
        ClusterMachineListing.new(
          @compute_resource,
          nodes: -> { read_nodes },
          rows: -> { read_rows }
        )
      end
      listing = block_given? ? yield(build) : build.call
      listing.call(filters)
    end

    # The membership answer consumed by endpoint identity.
    def probe
      take(@probe)
    end

    # The role lane consumed by the cluster role index.
    def roles
      start_role_lane
      slot = @role_mutex.synchronize { @role_slot }
      return nil unless slot

      take(slot)
    end

    private

    def read_nodes
      take(@nodes)
    end

    def read_rows
      start_rows_hop
      take(@rows)
    end

    def start_rows_hop
      fresh = @rows[:mutex].synchronize do
        next false if @rows[:started] || @rows[:future].completed?

        @rows[:started] = true
        true
      end
      return unless fresh

      spawn_hop(@rows) do
        hop_client = @compute_resource.fresh_endpoint_client
        begin
          # Plain attributes cross the future; the request client rehydrates them.
          hop_client.servers.all({}).map(&:attributes)
        ensure
          close_hop_client(hop_client)
        end
      end
    end

    def start_role_lane
      wait_for_cold_verdict if @verdict.nil?
      return nil unless @verdict

      fresh = @role_mutex.synchronize do
        next false if @role_reader.nil? || @role_slot

        @role_slot = take_slot(Future.new)
        true
      end
      return nil unless fresh

      runner = @role_reader
      start_hop(@role_slot) do
        hop_client = @compute_resource.fresh_endpoint_client
        begin
          runner.call(hop_client)
        ensure
          close_hop_client(hop_client)
        end
      end
      nil
    end

    def wait_for_cold_verdict
      @probe[:thread]&.join
    end

    def start_cold_probe_hop
      start_hop(@probe) do
        answer =
          begin
            hop_client = @compute_resource.fresh_endpoint_client
            begin
              hop_client.supports_clusters?
            ensure
              close_hop_client(hop_client)
            end
          end
        @verdict = answer
        start_nodes_hop if answer
        answer
      ensure
        settle_unstarted(@nodes)
        settle_unstarted(@rows) unless @verdict
      end
    end

    def start_nodes_hop
      start_hop(@nodes) do
        hop_client = @compute_resource.fresh_endpoint_client
        begin
          # Materialize names before the hop client closes.
          hop_client.cluster_nodes.all.map { |node| node.name.to_s.strip }
        ensure
          close_hop_client(hop_client)
        end
      end
    end

    def settle_unstarted(slot)
      slot[:mutex].synchronize do
        next if slot[:started] || slot[:future].completed?

        slot[:future].complete(nil)
      end
    end

    def take_slot(future)
      { future: future, pending: true, started: false, thread: nil, mutex: Mutex.new }
    end

    def start_hop(slot, &body)
      slot[:started] = true
      spawn_hop(slot, &body)
    end

    def spawn_hop(slot, &body)
      slot[:thread] = Thread.new do
        Rails.application.executor.wrap do
          slot[:future].complete(body.call)
        rescue Exception => e # rubocop:disable Lint/RescueException
          slot[:future].fail_with(e)
        ensure
          unless slot[:future].completed?
            slot[:future].fail_with(RuntimeError.new('the listing hop thread died before it answered'))
          end
        end
      end
    end

    # Only the first consumer claims a lane; later consumers use the live path.
    def take(slot)
      claimed = slot[:mutex].synchronize do
        if slot[:pending]
          slot[:pending] = false
          true
        end
      end
      return nil unless claimed

      value = slot[:future].value
      slot[:thread]&.join
      value
    end

    def close_hop_client(client)
      client.close
    rescue StandardError
      nil
    end
  end
end
