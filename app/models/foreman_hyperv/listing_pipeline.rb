# frozen_string_literal: true

module ForemanHyperv
  # The listing's endpoint-side reads, started together (PLG-33b).
  #
  # The measured reason (stage decomposition behind §66's ladder, and the
  # production.log rows that opened PLG-33b): one page load runs FIVE remote
  # hops SEQUENTIALLY — the cluster probe (0.67 s warm, 22–44 s cold), the
  # cluster node list (2.6 s), the endpoint's own rows (0.7 s), and then the
  # already-parallel per-node reads (PLG-33). A cold WinRM read costs tens of
  # seconds on EVERY hop, so a first load after an idle gap pays the SUM of the
  # cold hops (measured 172.9 s = 44 s probe + 124 s listing), which is exactly
  # what the workstation waits through. This class starts the three
  # endpoint-side hops at the top of the request so the page waits for its
  # SLOWEST single hop instead of for their sum.
  #
  # Each hop composes its OWN freshly composed client (Hyperv#fresh_endpoint_client)
  # on its own thread inside the executor.wrap block, and closes it in an
  # ensure block the moment the hop's read finishes or raises — no client
  # outlives the thread that composed it (R3). The WinRM layer under a fog
  # client is per-connection scratch, so one client answers exactly one thread
  # at a time (the rule PLG-33's fan-out holds by construction, and R22 before
  # it). The three shells join the fan-out's bound from the other side — the
  # probe and node list are consumed before the node reads start, so at most
  # one pipeline thread (the endpoint rows) is still in flight during the
  # fan-out.
  #
  # Every read is CONSUMED, never discarded, by the page that started it:
  # the tri-state gate takes the probe, ClusterNodeServers takes the node list
  # and the endpoint rows. A future is taken at most once — a second listing
  # on the same resource re-reads live, exactly as every pre-PLG-33b listing
  # did (the §58 ghost-machine ruling forbids answering a later listing from
  # an earlier read). A speculative read whose answer nobody wants — the gate
  # says stand-alone — is silently discarded: it was not an error the operator
  # needs to see on a resource that has no cluster.
  #
  # PLG-33c adds the fourth hop — the cluster role listing — started the
  # INSTANT the probe lands YES, not by the render that consumes it. The gate
  # is then already answered (the probe said cluster), so the Registration
  # column and the HA rows take this lane instead of paying their own sync
  # confirmation probe + roles read at render time. It is chained to the
  # probe rather than fired at construction because a stand-alone endpoint
  # must never be taxed a roles read on a cluster it does not have.
  #
  # Fail-soft by construction: if a client cannot even be composed the
  # pipeline does not exist and the whole page runs today's sequential path
  # verbatim. Every hop is bounded by the PLG-16 WinRM waits its client was
  # composed with, so a speculative read can never outlive the waits the
  # sequential page already accepted.
  class ListingPipeline
    # One hop's answer or error, delivered to whichever consumer takes it.
    # The error is re-raised on the CONSUMER's thread, not swallowed here:
    # every consumption site already rescues, warns and degrades exactly as
    # the sequential path does, and that is the text the operator reads.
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

      # Whether an answer (of either kind) has landed. The hop thread's exit
      # path asks this so a thread that dies without completing never leaves
      # the future waiting for an answer only it could write.
      def completed?
        !@queue.empty?
      end

      # Blocks until the hop thread answers — with NO timeout of its own. That
      # is the invariant, not an oversight: this pop is unbounded ONLY because
      # the hop that fills it can never run unbounded, and the reason it cannot
      # is pinned by test_every_pipeline_hop_client_carries_the_winrm_waits
      # (test/models/hyperv_listing_pipeline_test.rb). Every client a hop can
      # ride is composed by that hop's own thread through fresh_endpoint_client,
      # which comes from Hyperv#fog_client_options, which sets
      # hyperv_operation_timeout and hyperv_receive_timeout on EVERY composed
      # client (the PLG-16 waits, WINRM_OPERATION_TIMEOUT/WINRM_RECEIVE_TIMEOUT).
      # So each hop's fog call ends on its own, complete/fail_with fires on that
      # thread, and the queue is always written. If that factory ever stopped
      # setting the waits, this pop would outlive every bound THIS plugin
      # guarantees — the hop would ride the gem's own timeout guesses, the very
      # thing PLG-16 refused to rely on — and a stalled cold hop could hold a
      # page thread well past any page's worth of waiting. The test fails RED
      # before that regression ever ships.
      def value
        kind, payload = @queue.pop
        raise payload if kind == :error

        payload
      end
    end

    # The pipeline starts with the compute resource reference and the optional
    # role-listing reader block. Returns nil when the pipeline cannot exist at
    # all (a client will not compose) — the caller then runs today's sequential
    # path, and the page's reads all happen on the resource's own client as
    # they do today. The block is the role-listing reader (PLG-33c): given the
    # fourth fresh client, it answers the roles this page's role index will be
    # built from (Hyperv#pipelined_role_read). Each hop composes its own client
    # inside its thread (R3: the client lives and dies on the thread that made
    # it) so no client crosses thread boundaries.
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
      # The block never raises: whatever the hop does to the thread's own
      # stack (Exception escapes rescue), the hop's future is answered, so no
      # consumer can block on a thread that has already ended. StandardError
      # is handed to the consumer (its rescue knows the operator-facing
      # words); anything else arrives as an error no rescue claims, matching
      # the sequential path letting it escape.
      start_hop(@probe) do
        hop_client = @compute_resource.send(:fresh_endpoint_client)
        begin
          answer = hop_client.respond_to?(:supports_clusters?) && hop_client.supports_clusters?
          # PLG-33c: the gate said CLUSTER on this thread — start the roles
          # read NOW so it overlaps the node fan-out instead of following it
          # at render. Chained here rather than fired at construction because
          # a stand-alone answer must not dial a roles read on a cluster the
          # endpoint does not have; starting BEFORE the probe's future answers
          # means any consumer that takes the probe and then takes the lane
          # always finds the slot in place.
          start_role_lane if answer && @role_reader
          answer
        ensure
          close_hop_client(hop_client)
        end
      end
      start_hop(@nodes) do
        hop_client = @compute_resource.send(:fresh_endpoint_client)
        begin
          hop_client.cluster_nodes
        ensure
          close_hop_client(hop_client)
        end
      end
      start_hop(@rows) do
        hop_client = @compute_resource.send(:fresh_endpoint_client)
        begin
          hop_client.servers.all({})
        ensure
          close_hop_client(hop_client)
        end
      end
    end

    # The gate's answer (Hyperv#cluster_endpoint?). Taken at most once; nil
    # when already taken, so the caller reads the probe itself.
    def take_probe
      take(@probe)
    end

    # The cluster's node list raw, exactly what client.cluster_nodes answers.
    def take_nodes
      take(@nodes)
    end

    # The endpoint's rows raw, exactly what client.servers.all({}) answers.
    def take_rows
      take(@rows)
    end

    # PLG-33c: the cluster role listing. Started by the probe thread the
    # moment it answers CLUSTER (see initialize), so it overlaps the node
    # fan-out; the page's role index takes the answer instead of paying its
    # own confirmation probe plus roles read at render. Idempotent: a gate
    # re-evaluated in the same request cannot double-dial. Taking before the
    # lane exists (a stand-alone gate, a raising probe, a pipeline built
    # without a reader) answers nil — the consumer then runs the sequential
    # read verbatim. A lane that FAILED raises on this thread, like every
    # other hop.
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
          hop_client = @compute_resource.send(:fresh_endpoint_client)
          begin
            runner.call(hop_client)
          ensure
            close_hop_client(hop_client)
          end
        end
      end
      nil
    end

    # The lane's roles raw, or nil when no lane was started (or was already
    # taken — claim-once, exactly like every other hop).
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
          # StandardError rides this branch too; consumers receive the error
          # and every consumption site already rescues, warns and degrades
          # exactly as the sequential path does.
          slot[:future].fail_with(e)
        ensure
          # Thread#kill runs no rescue on the killed thread — a hop killed
          # between the read and its answer landing would leave the future
          # unanswered forever, and its consumer waiting on a thread that
          # has already ended. ensure runs on that exit too, so the future
          # arrives NAMED: every consumer already rescues, warns and
          # degrades exactly as it does for a hop that raised.
          unless slot[:future].completed?
            slot[:future].fail_with(RuntimeError.new('the listing hop thread died before it answered'))
          end
        end
      end
    end

    # Claim-once: the first consumer waits for the hop (and receives its
    # raise); later consumers get nil and re-read live. The claim is atomic
    # but the wait happens outside the mutex — a cold hop must not block the
    # other consumers behind a mutex join.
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

    # Close a hop's client after the hop completes or raises. Fail-soft: a
    # client that cannot close (transport already dead, gem internal) does not
    # change the hop's answer or error — the future is already written by that
    # point.
    def close_hop_client(client)
      client.close if client.respond_to?(:close)
    rescue StandardError
      nil
    end
  end
end
