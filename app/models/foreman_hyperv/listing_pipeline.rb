# frozen_string_literal: true

require 'delegate'

module ForemanHyperv
  # Synchronous listing facade with explicit, separate probe and role lanes.
  class ListingPipeline
    Result = Struct.new(:rows, :dropped_nodes, keyword_init: true)

    # ClusterMachineListing composes node clients before it starts its workers.
    # These references defer that composition to the worker which actually
    # reads the node, while the mutex keeps the resource's node-client cache
    # safe when several workers compose at once.
    class ListingResource < SimpleDelegator
      def initialize(compute_resource)
        super
        @node_clients_mutex = Mutex.new
      end

      def client_for_node(node_name)
        NodeClientReference.new(self, node_name)
      end

      def real_client_for_node(node_name)
        @node_clients_mutex.synchronize { __getobj__.client_for_node(node_name) }
      end
    end

    class NodeClientReference
      def initialize(resource, node_name)
        @resource = resource
        @node_name = node_name
      end

      def servers
        ServersReference.new(@resource, @node_name)
      end
    end

    class ServersReference
      def initialize(resource, node_name)
        @resource = resource
        @node_name = node_name
      end

      def all(filters = {})
        @resource.real_client_for_node(@node_name).servers.all(filters)
      end
    end

    def self.start(compute_resource, verdict: nil, &role_reader)
      new(compute_resource, verdict: verdict, &role_reader)
    rescue StandardError => e
      Rails.logger.warn 'Hyper-V listing pipeline could not start for ' \
                        "#{compute_resource.name}: #{e.class}: #{e.message.to_s.lines.first.to_s.strip}"
      nil
    end

    # The public seam: ClusterNodeServers builds its fan-out through here, so
    # the adapter never references ClusterMachineListing directly.
    def self.build_machine_listing(compute_resource)
      ClusterMachineListing.new(compute_resource)
    end

    def initialize(compute_resource, verdict: nil, &role_reader)
      @compute_resource = compute_resource
      @verdict = verdict
      @verdict_state = verdict.nil? ? :pending : :answered
      @role_reader = role_reader
      @probe_taken = !verdict.nil?
      @roles_taken = false
    end

    # Keep the builder/yield protocol: ClusterNodeServers memoizes the object
    # returned by the builder across per-request filter keys.
    def machines(filters = {})
      build = lambda do
        ClusterMachineListing.new(
          listing_resource,
          nodes: -> { read_nodes },
          rows: -> { read_rows }
        )
      end
      listing = block_given? ? yield(build) : build.call
      listing.call(filters)
    end

    # The endpoint lane is a separate one-shot contract, not part of #machines.
    def endpoint_probe
      return nil if @probe_taken

      @probe_taken = true
      read_verdict
      @verdict
    end

    # The role lane has its own one-shot contract and verdict gate.
    def role_read
      return nil if @roles_taken

      @roles_taken = true
      read_verdict
      return nil unless @verdict && @role_reader

      @role_reader.call(request_client)
    end

    private

    def listing_resource
      @listing_resource ||= ListingResource.new(@compute_resource)
    end

    def read_nodes
      prepare_verdict
      return nil unless @verdict

      request_client.cluster_nodes.all.map { |node| node.name.to_s.strip }
    end

    def read_rows
      prepare_verdict
      return nil unless @verdict

      # The unreadable-node fallback can call this reader directly on the
      # request thread. Dispatch that case through the bounded pool; an
      # existing fan-out worker stays on its current worker. The row client
      # closes on that worker, while the request client remains tracked by the
      # existing ClientRegistry until executor completion.
      read = lambda do
        hop_client = nil
        begin
          # Object (not Exception) masks Thread#kill. Keep only client
          # acquisition/registration in the critical section; the network read
          # stays immediately interruptible and the outer ensure owns cleanup.
          Thread.handle_interrupt(Object => :never) do
            hop_client = @compute_resource.fresh_endpoint_client
            ForemanHyperv::ClientRegistry.track(hop_client)
          end
          hop_client.servers.all({}).map(&:attributes)
        ensure
          close_hop_client(hop_client)
        end
      end
      return read.call if ForemanHyperv::BoundedFanOut.worker?

      ForemanHyperv::BoundedFanOut.map([nil], limit: 1) { read.call }.first
    end

    def prepare_verdict
      read_verdict
    rescue StandardError
      # The established live listing path is the degradation for an
      # indeterminate or failed gate.
      nil
    end

    def read_verdict
      return @verdict if @verdict_state == :answered
      raise @probe_error if @verdict_state == :failed

      answer = request_client.supports_clusters?
      @verdict = answer
      @verdict_state = :answered
      answer
    rescue Exception => e # rubocop:disable Lint/RescueException
      @probe_error = e
      @verdict_state = :failed
      raise
    end

    def request_client
      @request_client ||= begin
        client = @compute_resource.fresh_endpoint_client
        ForemanHyperv::ClientRegistry.track(client)
        client
      end
    end

    # Never under an interrupt mask: the timer thread of Timeout inherits it, and every HTTP call
    # then lasts its whole timeout. After a kill the executor closes the client.
    def close_hop_client(client)
      return unless client

      begin
        client.close if client.respond_to?(:close)
      rescue StandardError
        nil
      end
      ForemanHyperv::ClientRegistry.untrack(client)
    end
  end
end
