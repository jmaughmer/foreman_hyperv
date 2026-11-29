# frozen_string_literal: true

module ForemanHyperv
  # Every fog client a request dials is registered here and closed when that
  # request ends: the WinRM layer under a fog client is per-connection scratch
  # that outlives its request otherwise, and a long-lived web process accumulates
  # one orphaned shell pipeline per dial. The registry rides
  # ActiveSupport::IsolatedExecutionState, so a client tracked by one thread is
  # never closed underneath another and the request's completion closes only the
  # clients that thread composed. A client that refuses to close is logged at
  # debug and skipped: the request already has its answer, and a teardown error
  # must not become the failure an operator sees.
  module ClientRegistry
    KEY = :foreman_hyperv_fog_clients

    class << self
      # Returns the tracked client so a composition site wraps in place.
      def track(client)
        registry << client
        client
      end

      def close_all
        clients = registry
        ActiveSupport::IsolatedExecutionState[KEY] = []
        clients.each do |client|
          next unless client.respond_to?(:close)

          client.close
        rescue StandardError => e
          Rails.logger&.debug("foreman_hyperv: fog client close failed (#{e.class}: #{e.message})")
        end
      end

      private

      def registry
        ActiveSupport::IsolatedExecutionState[KEY] ||= []
      end
    end
  end
end
