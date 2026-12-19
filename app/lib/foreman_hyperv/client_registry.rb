# frozen_string_literal: true

module ForemanHyperv
  # Tracks every fog client dialed during a request and closes them when it
  # ends; a client that refuses to close is logged and skipped. A client
  # tracked WITH a pool key hands itself to ClientPool at request end instead
  # (the pool closes it at once while hyperv_keep_session is off), so the
  # next request to the same endpoint can reuse the warm session.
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
