# frozen_string_literal: true

# hygiene: size-exempt

require 'securerandom'
require 'digest'
require 'fileutils'
require 'json'
require 'socket'
require 'timeout'
require 'uri'

module ForemanHyperv
  # The bootdisk transfer store: the staging handoff between the worker that
  # GENERATES an ISO and the Hyper-V host that PULLS it (spike 0.1: WinRM push
  # measured 0.54-0.75 MB/s against the host's HTTP pull at 148.9 MB/s). The
  # TWO roots are the security boundary: the SERVED root holds only final
  # <32-hex-nonce>.iso files — BootdiskPullsController exposes exactly that
  # shape, anonymous-read, so the nonce is the whole URL secret for an ISO
  # carrying host keys — and the STAGING root (0700) holds temps and sidecars
  # named for the janitor contract. Both roots must be visible to the process
  # that ANSWERS the pull (shared storage on split containers; the RUNBOOK
  # carries the requirement). stage() ORDER is the contract: URL first (a
  # blank base refuses before a byte), probe second (a typo refuses before
  # the hash pass), chmod+fsync before the rename, and a failed rename takes
  # the sidecar too. Out of fog; Setting reads happen at operation time only.
  module BootdiskTransfer
    # stage()'s answer: everything fog's fetch_url_to_path verifies, plus the
    # nonce discard() takes. The host-side NAME is the ISO basename core hands
    # attach/delete — never the nonce.
    Staged = Struct.new(:nonce, :url, :sha256, :bytes, keyword_init: true)

    class ConfiguredRootError < StandardError; end

    # Refusal when the pull URL answers no TCP connection (N8's pre-stage
    # probe; scope: Foreman's own network view — the pull itself proves the
    # node side). CONSTANTS LIVE AT MODULE SCOPE: inside `class << self` they
    # would not resolve as BootdiskTransfer::NAME from outside (measured).
    BOOTDISK_URL_UNREACHABLE_REFUSAL = 'The boot disk file cannot be staged for the host to pull: %<url>s ' \
                                       'does not answer a TCP connection from Foreman (%<error>s). Check the ' \
                                       'boot disk pull base URL setting (it overrides the unattended URL for ' \
                                       'the pull) and that the port it names is listening. Nothing was staged.'

    # Patience a crashed ride gets: healthy files live MINUTES (iso_upload's
    # ensure deletes before iso_attach runs) and four hours already covers a
    # 245 MiB ISO at the 128 KiB/s WAN floor — the cap holds crash residue of
    # a key-bearing file behind an anonymous URL.
    JANITOR_MAX_AGE = 4 * 3600

    # The name contracts — a file either matches what stage() writes or it
    # is not the janitor's to delete: anchored, lowercase hex, extension
    # included.
    JANITOR_SERVED_NAME = /\A[0-9a-f]{32}\.iso\z/
    JANITOR_STAGING_NAME = /\Astaging-[0-9a-f]{32}\.(?:iso\.part|json)\z/

    # Production NEVER sets the accessors: readers resolve override-first
    # (tests), else settings, per operation — nothing at boot. Blank stays
    # the documented dormant state.
    class << self
      attr_accessor :served_root, :staging_root

      # Create the roots if missing at the measured modes: served 0711
      # (searchable, not listable) and staging 0700. An existing root keeps
      # the operator's mode; mkdir applies the worker umask, so the mode is
      # set explicitly after creation.
      def ensure_roots!
        ensure_root!(served_root!, 0o711)
        ensure_root!(staging_root!, 0o700)
      end

      # Copy the source into the served root under a fresh nonce.
      # PRECONDITION: both roots EXIST (missing roots raise ENOENT through).
      # COPIES, never renames: PrivateTmp is a different filesystem (measured
      # EXDEV). Returns the Staged handoff; raises on any real failure.
      def stage(src, machine: nil)
        served = served_root!
        staging = staging_root!
        base = File.basename(src.to_s)
        raise ArgumentError, format(_('%<src>s is not a regular file'), src: src) if base.blank? || !File.file?(src)

        # URL first (failures would orphan a file), probe before the hash.
        base_url = transfer_url!
        require_url_reachable!(base_url)
        bytes = File.size(src)
        sha256 = Digest::SHA256.file(src).hexdigest
        nonce = SecureRandom.hex(16)
        url = "#{base_url}/#{nonce}.iso"
        tmp = File.join(staging, "staging-#{nonce}.iso.part")
        sidecar = File.join(staging, "staging-#{nonce}.json")
        final = File.join(served, "#{nonce}.iso")

        staged_written = false
        begin
          FileUtils.cp(src, tmp)
          # The worker's umask (0600 under PrivateTmp) is not the reader's.
          File.chmod(0o644, tmp)
          # Durability BEFORE visibility: fsync before the rename publishes.
          File.open(tmp, 'rb', &:fsync)
          write_sidecar(sidecar, nonce: nonce, machine: machine, source: base, bytes: bytes, sha256: sha256)
          staged_written = true
          FileUtils.mv(tmp, final)
        rescue StandardError
          FileUtils.rm_f(tmp)
          FileUtils.rm_f(sidecar) if staged_written || File.file?(sidecar)
          # A cross-filesystem mv can leave a PARTIAL file under the final
          # name; the served root holds only complete files.
          FileUtils.rm_f(final)
          raise
        end

        Staged.new(nonce: nonce, url: url, sha256: sha256, bytes: bytes)
      end

      # Delete the staged file and sidecar for a nonce. Best-effort (the
      # janitor sweeps strays); a non-nonce never touches the disk.
      def discard(nonce)
        n = nonce.to_s
        return unless n.match?(/\A[0-9a-f]{32}\z/)

        served = served_root!
        staging = staging_root!
        begin
          FileUtils.rm_f(File.join(served, "#{n}.iso"))
          FileUtils.rm_f(File.join(staging, "staging-#{n}.json"))
        rescue StandardError
          nil
        end
      end

      # The pull endpoint's ONE read, gated by the store's own name contract
      # (the same JANITOR_SERVED_NAME the sweep guards); dormant raises 503.
      def staged_file(name)
        return nil unless name.to_s.match?(JANITOR_SERVED_NAME)

        path = File.join(served_root!, name.to_s)
        File.file?(path) ? path : nil
      end

      # The janitor: the age-only sweep of BOTH roots, catching the files of
      # a crashed ride. Age-only is a safety property — no ownership
      # questions, so it can run blindly hourly, and age is file MTIME, never
      # the sidecar. Dormant answers nil; absent roots answer zero counts;
      # EACCES travels to the cron log; a run whose unlinks ALL fail answers
      # counts with a Rails.logger.warn.
      def sweep(now: Time.now.utc, max_age: JANITOR_MAX_AGE)
        cutoff = now - max_age
        begin
          served = served_root!
          staging = staging_root!
        rescue ConfiguredRootError
          # One blank setting answers fully-dormant, as stage does.
          return nil
        end

        seen = { removed: 0, failed: 0, first_error: nil }
        sweep_dir(served, JANITOR_SERVED_NAME, cutoff, seen)
        served_removed = seen[:removed]
        sweep_dir(staging, JANITOR_STAGING_NAME, cutoff, seen)

        counts = { served: served_removed, staging: seen[:removed] - served_removed }
        removed = counts[:served] + counts[:staging]
        if removed.positive?
          Rails.logger.info("ForemanHyperv::BootdiskTransfer.sweep: removed #{counts[:served]} served ISO(s), " \
                            "#{counts[:staging]} staging file(s) older than #{max_age}s")
        end
        if seen[:failed].positive?
          Rails.logger.warn("ForemanHyperv::BootdiskTransfer.sweep: #{seen[:failed]} unlink failure(s), " \
                            "first: #{seen[:first_error].class}: #{seen[:first_error].message}")
        end
        counts
      end

      # The N8 pre-stage seam (public: tests answer through it): the URL is
      # not a typo, dead port, or unroutable host — from FOREMAN'S view; that
      # the node reaches it is what the pull proves. TCP-only: a TLS check
      # would refuse a legitimate internal-CA base URL.
      def pull_url_reachable?(url)
        uri = URI.parse(url.to_s)
        return false unless %w[http https].include?(uri.scheme)
        return false if uri.host.blank?

        Timeout.timeout(5) { TCPSocket.open(uri.host, uri.port) }.close
        true
      rescue Timeout::Error, SocketError, SystemCallError, URI::Error
        false
      end

      private

      # The seam's false refuses naming the composed URL and its setting.
      def require_url_reachable!(url)
        return if pull_url_reachable?(url)

        raise ForemanHyperv::OperationRefused,
              format(BOOTDISK_URL_UNREACHABLE_REFUSAL, url: url, error: 'no TCP answer within five seconds')
      end

      def ensure_root!(root, mode)
        return if File.directory?(root)

        # Collect the components ABOUT to be created by walking up to the
        # first existing ancestor (mkdir_p silently ignores a block).
        missing = []
        node = root
        until File.directory?(node)
          missing << node
          parent = File.dirname(node)
          break if parent == node # reached the filesystem root

          node = parent
        end
        FileUtils.mkdir_p(root)
        # chmod EVERY component created: under a 0077 umask fresh ancestors
        # would stay 0700 and the served root permanently 403. A racing chmod
        # tolerates the error; the mkdir above deliberately does not.
        missing.each { |dir| chmod_tolerant(dir, mode) }
      end

      # Only called on a directory just created: a mid-call race is not ours.
      def chmod_tolerant(dir, mode)
        File.chmod(mode, dir)
      rescue SystemCallError
        nil
      end

      # lstat first: a symlink is never followed or removed, and a
      # non-regular file wearing a nonce name is not ours; mtime is the only
      # age read. Dir.children ENOENT answers zero (not an error); any other
      # directory error travels to the cron log. Unlink races are swallowed
      # but COUNTED — swallowed is not invisible.
      def sweep_dir(root, pattern, cutoff, seen)
        Dir.children(root).each do |name|
          next unless name.match?(pattern)

          path = File.join(root, name)
          begin
            stat = File.lstat(path)
            next unless stat.file?
            next unless stat.mtime < cutoff

            File.unlink(path)
            seen[:removed] += 1
          rescue SystemCallError => e
            seen[:failed] += 1
            seen[:first_error] ||= e
          end
        end
      rescue Errno::ENOENT
        nil
      end

      def served_root!
        root = (served_root.presence || Setting[:hyperv_bootdisk_pull_root].to_s).strip
        raise ConfiguredRootError, _('hyperv_bootdisk_pull_root is not configured') if root.blank?

        # chomp ONE trailing slash (the common misconfiguration) without
        # annihilating a root configured as '/' itself.
        root.length > 1 ? root.chomp('/') : root
      end

      def staging_root!
        root = (staging_root.presence || Setting[:hyperv_bootdisk_staging_root].to_s).strip
        raise ConfiguredRootError, _('hyperv_bootdisk_staging_root is not configured') if root.blank?

        root.length > 1 ? root.chomp('/') : root
      end

      # The pull's base: the N8 override first (hosts may reach Foreman on a
      # different authority than provisioning), else the unattended URL.
      # Trusted deployment config like the smart-proxy URLs; the only
      # untrusted bytes downstream are the generated nonce. One trailing
      # slash is chomped; a configured double slash is left as configured.
      def transfer_url!
        base = Setting[:hyperv_bootdisk_pull_base_url].to_s.strip
        base = Setting[:unattended_url].to_s.strip if base.empty?
        if base.empty?
          raise ForemanHyperv::OperationRefused,
                _('The bootdisk transfer is refused: neither the boot disk pull base URL nor the ' \
                  'unattended URL is set, so the host could not be told where to fetch from. ' \
                  'Nothing was staged.')
        end

        "#{base.chomp('/')}/bootdisk-pull"
      end

      # Sidecar: identity for whoever debugs a stale ride. The janitor's age
      # decision reads mtime, never staged_at; the name matches the sweep.
      def write_sidecar(path, nonce:, machine:, source:, bytes:, sha256:)
        meta = {
          nonce: nonce,
          machine: machine,
          source: source,
          bytes: bytes,
          sha256: sha256,
          staged_at: Time.now.utc.strftime('%Y-%m-%dT%H:%M:%SZ')
        }
        File.write(path, JSON.generate(meta))
      end
    end
  end
end
