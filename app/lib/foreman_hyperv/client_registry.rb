# frozen_string_literal: true

module ForemanHyperv
  # Closes every fog client opened during a request when it ends. A client with a pool key goes
  # to ClientPool instead.
  module ClientRegistry
    KEY = :foreman_hyperv_fog_clients

    class << self
      # Returns the tracked client so a composition site wraps in place.
      # +pool_key+ marks the client as poolable: the key is the checkout key
      # ClientPool answers for the same connection.
      def track(client, pool_key: nil)
        registry << { client: client, pool_key: pool_key, born_at: ForemanHyperv::ClientPool.birth_of(client) }
        client
      end

      # Transfers an explicitly owned client back to its caller's ensure.
      # The executor still owns anything left registered after an interrupt.
      def untrack(client)
        registry.reject! { |entry| entry[:client].equal?(client) }
        client
      end

      def close_all
        entries = registry
        ActiveSupport::IsolatedExecutionState[KEY] = []
        entries.each do |entry|
          if entry[:pool_key]
            ForemanHyperv::ClientPool.checkin(entry[:pool_key], entry[:client], born_at: entry[:born_at])
          else
            entry[:client].close
          end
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
