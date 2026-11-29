# frozen_string_literal: true

module ForemanHyperv
  # The listing's endpoint-side reads, started together. A first load after an
  # idle gap otherwise pays the SUM of the cold WinRM hops; starting them at the
  # top of the request makes the page wait for its SLOWEST hop instead. Each hop
  # composes its own fresh client on its own thread and closes it in an ensure —
  # one client answers exactly one thread at a time. Every read is consumed, not
  # discarded, by the page that started it; a future is taken at most once, so a
  # later listing re-reads live. Fail-soft: a client that cannot compose means
  # no pipeline and the page runs the sequential path verbatim.
  class ListingPipeline
    # One hop's answer or error, delivered to whichever consumer takes it. The
    # error is re-raised on the CONSUMER's thread: every consumption site
    # already rescues, warns and degrades exactly as the sequential path does.
    class Future
      def initialize
        @queue = Queue.new
      end

      def complete(value)
        @queue << [:ok, value]
      end

      def fail_with(error)
        @queue << [:error, error]
      end

      def completed?
        !@queue.empty?
      end

      # Blocks until the hop answers, with NO timeout of its own: every composed
      # client carries the WinRM waits from Hyperv#fog_client_options, so each
      # hop's fog call ends on its own and the queue is always written. A test
      # pins that factory.
      def value
        kind, payload = @queue.pop
        raise payload if kind == :error

        payload
      end
    end

    # Returns nil when the pipeline cannot exist at all (a client will not
    # compose). The block answers the roles from the fourth fresh client.
    def self.start(compute_resource, &role_reader)
      new(compute_resource, &role_reader)
    rescue StandardError => e
      Rails.logger.warn "Hyper-V listing pipeline for #{compute_resource.name} could not start: " \
                        "#{e.class}: #{e.message.to_s.lines.first.to_s.strip}"
      nil
    end

    def initialize(compute_resource, &role_reader)
      @compute_resource = compute_resource
      @probe = take_slot(Future.new)
      @nodes = take_slot(Future.new)
      @rows = take_slot(Future.new)
      @role_reader = role_reader
      @role_mutex = Mutex.new
      @role_slot = nil
      start_hop(@probe) do
        hop_client = @compute_resource.fresh_endpoint_client
        begin
          answer = hop_client.supports_clusters?
          # The roles read starts the instant the gate says CLUSTER, so it
          # overlaps the node fan-out instead of following it at render.
          start_role_lane if answer && @role_reader
          answer
        ensure
          close_hop_client(hop_client)
        end
      end
      start_hop(@nodes) do
        hop_client = @compute_resource.fresh_endpoint_client
        begin
          hop_client.cluster_nodes
        ensure
          close_hop_client(hop_client)
        end
      end
      start_hop(@rows) do
        hop_client = @compute_resource.fresh_endpoint_client
        begin
          hop_client.servers.all({})
        ensure
          close_hop_client(hop_client)
        end
      end
    end

    def take_probe
      take(@probe)
    end

    def take_nodes
      take(@nodes)
    end

    def take_rows
      take(@rows)
    end

    # Idempotent: a re-evaluated gate cannot double-dial. Taking before the lane
    # exists answers nil — the consumer runs the sequential read verbatim.
    def start_role_lane(&read)
      started = false
      @role_mutex.synchronize do
        unless @role_slot
          @role_slot = take_slot(Future.new)
          started = true
        end
      end
      runner = read || @role_reader
      if started && runner
        start_hop(@role_slot) do
          hop_client = @compute_resource.fresh_endpoint_client
          begin
            runner.call(hop_client)
          ensure
            close_hop_client(hop_client)
          end
        end
      end
      nil
    end

    # The lane's roles raw, or nil when no lane was started (or was taken).
    def take_role_lane
      slot = @role_mutex.synchronize { @role_slot }
      return nil unless slot

      take(slot)
    end

    private

    def take_slot(future)
      { future: future, pending: true, mutex: Mutex.new }
    end

    def start_hop(slot)
      Thread.new do
        Rails.application.executor.wrap do
          slot[:future].complete(yield)
        rescue Exception => e # rubocop:disable Lint/RescueException
          slot[:future].fail_with(e)
        ensure
          # The future is answered on every exit (including a killed thread) so
          # no consumer can block on a hop thread that has already ended.
          unless slot[:future].completed?
            slot[:future].fail_with(RuntimeError.new('the listing hop thread died before it answered'))
          end
        end
      end
    end

    # Claim-once: the first consumer waits and receives the answer; later
    # consumers get nil and re-read live. The wait happens outside the mutex.
    def take(slot)
      claimed = slot[:mutex].synchronize do
        if slot[:pending]
          slot[:pending] = false
          true
        end
      end
      return nil unless claimed

      slot[:future].value
    end

    def close_hop_client(client)
      client.close if client.respond_to?(:close)
    rescue StandardError
      nil
    end
  end
end
