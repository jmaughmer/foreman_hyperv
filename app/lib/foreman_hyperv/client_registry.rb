# frozen_string_literal: true

module ForemanHyperv
  # Tracks every fog client dialed during a request and closes them when it
  # ends; a client that refuses to close is logged and skipped.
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
