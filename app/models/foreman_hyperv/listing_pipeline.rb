# frozen_string_literal: true

module ForemanHyperv
  # The listing's endpoint-side reads, started together. A first load after an
  # idle gap otherwise pays the SUM of the cold WinRM hops; starting them at the
  # top of the request makes the page wait for its SLOWEST hop instead. What
  # starts when: a verdict the caller already holds true starts the reads at
  # t=0 with no probe to wait for; a cold start runs the probe first and chains
  # the reads behind its CLUSTER answer — a stand-alone endpoint pays the gate
  # alone, never a discarded full listing. Each hop composes its own fresh
  # client on its own thread and closes it in an ensure — one client answers
  # exactly one thread at a time. Every read is consumed, not discarded, by the
  # page that started it; a future is taken at most once, so a later listing
  # re-reads live. Fail-soft: a client that cannot compose means no pipeline
  # and the page runs the sequential path verbatim.
  class ListingPipeline
    # One hop's answer or error, delivered to whichever consumer takes it. The
    # error is re-raised on the CONSUMER's thread: every consumption site
    # already rescues, warns and degrades exactly as the sequential path does.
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

      # The flag, not the queue, is the answer: a consumer may have popped the
      # hop's answer before the hop thread reaches its own exit check, and an
      # emptied queue is not a dead hop.
      def completed?
        @answered == true
      end

      # Blocks until the hop answers, with NO timeout of its own: every composed
      # client carries the WinRM waits from Hyperv#fog_client_options, so each
      # hop's fog call ends on its own and the queue is always written.
      def value
        kind, payload = @queue.pop
        raise payload if kind == :error

        payload
      end
    end

    # Returns nil when the pipeline cannot exist at all (a client will not
    # compose). +verdict+ is the membership answer the caller already holds:
    # +true+ starts the reads at t=0 with no probe to wait for; +nil+ (cold)
    # starts the probe and chains the reads behind its CLUSTER answer. The
    # block answers the roles from the fourth fresh client. +rows+ false
    # skips the speculative endpoint-rows hop: a filtered listing never
    # consumes it (it re-reads with its own filters), so the hop would pay a
    # shell for an answer nothing walks.
    def self.start(compute_resource, verdict: nil, rows: true, &role_reader)
      new(compute_resource, verdict: verdict, rows: rows, &role_reader)
    rescue StandardError => e
      Rails.logger.warn "Hyper-V listing pipeline for #{compute_resource.name} could not start: " \
                        "#{e.class}: #{e.message.to_s.lines.first.to_s.strip}"
      nil
    end

    def initialize(compute_resource, verdict: nil, rows: true, &role_reader)
      @compute_resource = compute_resource
      @role_reader = role_reader
      @role_mutex = Mutex.new
      @role_slot = nil
      @probe = take_slot(Future.new)
      @nodes = take_slot(Future.new)
      @rows = take_slot(Future.new)
      settle_unstarted(@rows) unless rows

      case verdict
      when true
        # The verdict is already known: no probe to wait for. The probe slot
        # settles so a taker — the verdict cache expiring mid-request —
        # degrades to asking the endpoint directly. The role lane stays
        # unstarted: a listing that never reads registration data (the
        # Associate VMs walk) pays no fourth client for it.
        settle_unstarted(@probe)
        start_nodes_and_rows_hops
      when false
        # A confident stand-alone pays nothing: nothing starts, and every slot
        # settles so a stray taker degrades instead of blocking.
        settle_unstarted(@probe)
        settle_unstarted(@nodes)
        settle_unstarted(@rows)
      else
        start_cold_probe_hop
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

    # Idempotent: a re-evaluated gate cannot double-dial.
    def start_role_lane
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

    # The lane's roles, started on demand: the lane exists only when a caller
    # actually reads registration data, and taking it is that caller's cue to
    # start (and wait for) it. With no role reader there is nothing to
    # allocate — the slot never exists and taking answers nil, the consumer's
    # cue to read the roles synchronously.
    def take_role_lane
      start_role_lane
      slot = @role_mutex.synchronize { @role_slot }
      return nil unless slot

      take(slot)
    end

    private

    # The cold ladder: the probe answers first; its CLUSTER answer chains the
    # reads the cluster page needs, so the page waits for the gate plus its
    # slowest read instead of the SUM of three cold hops. A probe that cannot
    # answer (a raise, a killed thread) leaves the reads unstarted — the
    # ensure settles them so any taker degrades to the sequential path instead
    # of blocking on a hop that will never run.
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
        start_nodes_and_rows_hops if answer
        answer
      ensure
        settle_unstarted(@nodes)
        settle_unstarted(@rows)
      end
    end

    # The two reads a cluster's page needs, started together. Each hop keeps
    # its own fresh client and ensure close — one client answers exactly one
    # thread at a time.
    def start_nodes_and_rows_hops
      start_hop(@nodes) do
        hop_client = @compute_resource.fresh_endpoint_client
        begin
          # Plain data crosses the future: a fog collection loads lazily on
          # whoever walks it — through a client this hop already closed — and
          # opens a WinRM shell nothing ever closes.
          hop_client.cluster_nodes.all.map { |node| node.name.to_s.strip }
        ensure
          close_hop_client(hop_client)
        end
      end
      start_hop(@rows) do
        hop_client = @compute_resource.fresh_endpoint_client
        begin
          # The rows cross the future as PLAIN attributes, read inside the hop:
          # a lazy collection loads through the closed hop client and opens a
          # WinRM shell nothing ever closes. The consumer rehydrates them onto
          # the request's own client (the cached_cluster_nodes idiom).
          hop_client.servers.all({}).map(&:attributes)
        ensure
          close_hop_client(hop_client)
        end
      end
    end

    # An unstarted slot settles with nil — the lane's "no answer" shape: a
    # taker degrades to the sequential path verbatim instead of blocking on a
    # hop that will never run. A started or already-answered slot is left
    # alone; its hop owns the future.
    def settle_unstarted(slot)
      return if slot[:started] || slot[:future].completed?

      slot[:future].complete(nil)
    end

    def take_slot(future)
      { future: future, pending: true, started: false, thread: nil, mutex: Mutex.new }
    end

    def start_hop(slot)
      slot[:started] = true
      slot[:thread] = Thread.new do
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
    # The hop thread is reaped here: it has answered, and its exit (the client
    # close) is bounded by the hop client's own contract waits — no hop thread
    # outlives the request that took its answer.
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
