# frozen_string_literal: true

module ForemanHyperv
  # The opt-in warm-session pool: ONE idle fog client per process, checked
  # out by connection key and checked in at request end (ClientRegistry's
  # completion hook), so the next request to the same endpoint reuses a warm
  # WinRM pipeline instead of paying authentication and module import again.
  # Inert while hyperv_keep_session is off. Three invariants keep it from
  # becoming a shell leak: a client is never closed under the mutex; the
  # idle timer re-checks object identity before closing; and after a fork
  # the pool drops its entries without closing them (the sockets belong to
  # the parent, and closing a duped descriptor can tear the parent's live
  # connection down).
  module ClientPool
    # The idle expiry and the age past which a candidate is stale.
    IDLE_TTL = 90
    MAX_AGE = 10.minutes

    @mutex = Mutex.new
    @pid = Process.pid
    @idle = nil
    @births = ObjectSpace::WeakMap.new
    @births_mutex = Mutex.new

    class << self
      # When this client was first seen, in whole seconds. Reuse never resets
      # it, so MAX_AGE limits a busy session too.
      def birth_of(client)
        @births_mutex.synchronize { @births[client] ||= Time.now.to_i }
      end

      # Answers a usable idle client for +key+, or builds one through the
      # block. A stale or unusable idle client is closed outside the mutex.
      def checkout(key)
        return yield unless pooled?

        taken, stale = @mutex.synchronize do
          drop_if_forked
          entry = @idle
          @idle = nil
          if entry && entry[:key] == key && fresh?(entry) && entry[:client].reusable?
            entry[:timer]&.cancel
            [entry[:client], nil]
          else
            [nil, entry]
          end
        end
        retire(stale)
        taken || yield
      end

      # Hands a request's client back for reuse: an unusable, expired, or
      # unpoolable client closes at once; a good one waits at most IDLE_TTL
      # seconds for the next matching checkout.
      def checkin(key, client, born_at: nil)
        born = born_at || birth_of(client)
        if !pooled? || !client.reusable? || expired_born?(born)
          retire_client(client)
          return
        end

        evicted = @mutex.synchronize do
          drop_if_forked
          old = @idle
          @idle = nil
          old
        end
        retire(evicted)

        timer = Concurrent::ScheduledTask.execute(IDLE_TTL) { expire_idle(client) }
        racing = @mutex.synchronize do
          drop_if_forked
          concurrent = @idle
          @idle = { key: key, client: client, created_at: born, timer: timer }
          concurrent
        end
        retire(racing)
      end

      # The process-exit drain: every idle client leaves with the process.
      def close_all
        entries = @mutex.synchronize do
          drop_if_forked
          list = @idle ? [@idle] : []
          @idle = nil
          list
        end
        entries.each { |entry| retire(entry) }
      end

      # The idle timer's callback — public so the race guard is testable
      # without reaching into the pool's state. The identity check IS the
      # guard: a timer firing after its client was checked out finds a nil
      # or different entry and closes nothing.
      def expire_idle(target)
        victim = @mutex.synchronize do
          drop_if_forked
          next nil unless @idle && @idle[:client].equal?(target)

          entry = @idle
          @idle = nil
          entry
        end
        retire(victim)
      end

      private

      def pooled?
        Setting[:hyperv_keep_session] == true
      end

      # A fork leaves the child with duped descriptors, not live connections:
      # the parent's idle client is never closed here.
      def drop_if_forked
        return if @pid == Process.pid

        @idle = nil
        @births_mutex.synchronize { @births = ObjectSpace::WeakMap.new }
        @pid = Process.pid
      end

      def fresh?(entry)
        entry[:created_at].to_f > (Time.now.utc.to_f - MAX_AGE.to_i)
      end

      def expired_born?(born_at)
        born_at && born_at.to_f <= (Time.now.utc.to_f - MAX_AGE.to_i)
      end

      # Cancels the entry's timer and closes its client OUTSIDE the mutex.
      def retire(entry)
        return unless entry

        entry[:timer]&.cancel
        retire_client(entry[:client])
      end

      def retire_client(client)
        return unless client

        client.close
      rescue StandardError => e
        Rails.logger&.debug("foreman_hyperv: pooled client close failed (#{e.class}: #{e.message})")
      end
    end

    at_exit { close_all }
  end
end
