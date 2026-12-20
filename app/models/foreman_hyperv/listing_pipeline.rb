# frozen_string_literal: true

module ForemanHyperv
  # Runs the slow reads of the machine list in parallel, so a cold page waits for the slowest
  # one and not for the sum. A known cluster reads its nodes at once; otherwise the cluster
  # probe runs first. Machines and roles are read when first asked for. Each read has its own
  # client on its own thread and is used once. When no client can be built, the page reads one
  # after the other.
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

    # nil when no client can be built. +verdict+ true means a known cluster; nil runs the probe
    # first. The block reads the roles.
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
        # A known cluster needs no probe. The slot is settled with nil, so a caller that still
        # asks reads the endpoint itself.
        settle_unstarted(@probe)
        start_nodes_hop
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

    # The machines of the endpoint, read on first use, because a filtered list never needs them.
    # A settled slot answers nil and the caller reads live.
    def take_rows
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

    # Starts the role read once. On a cold start it waits for the probe, so a host outside a
    # cluster is never asked for roles.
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

    # The cold gate's answer, waited out WITHOUT claiming the probe: the hop
    # thread memoizes the verdict before it exits, so the join both bounds the
    # wait and settles the gate. An unstarted (settled) slot has no thread,
    # and the gate stays closed.
    def wait_for_cold_verdict
      @probe[:thread]&.join
    end

    # The roles, started by the first caller. Without a role reader this is nil and the caller
    # reads them itself.
    def take_role_lane
      start_role_lane
      slot = @role_mutex.synchronize { @role_slot }
      return nil unless slot

      take(slot)
    end

    private

    # The probe first, then the node read. When the probe cannot answer, the waiting slots are
    # settled so that nobody blocks.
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
        # The rows hop is lazy: it settles with nil only when the probe did
        # not confirm the cluster — a confirmed cluster's first unfiltered
        # demand starts it; an unconfirmed one degrades to the live re-read.
        settle_unstarted(@rows) unless @verdict
      end
    end

    # The read a cluster's page needs, kept its own fresh client and ensure
    # close — one client answers exactly one thread at a time.
    def start_nodes_hop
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
    end

    # Settles a slot that never started with nil. The mutex keeps this from racing with a start.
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
          # The future is answered on every exit (including a killed thread) so
          # no consumer can block on a hop thread that has already ended.
          unless slot[:future].completed?
            slot[:future].fail_with(RuntimeError.new('the listing hop thread died before it answered'))
          end
        end
      end
    end

    # The first caller gets the answer, later ones nil. The wait is outside the mutex, and the
    # thread is joined here.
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
