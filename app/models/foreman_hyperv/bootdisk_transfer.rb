# frozen_string_literal: true

require 'securerandom'
require 'digest'
require 'fileutils'
require 'json'
require 'socket'
require 'uri'

module ForemanHyperv
  # Hands the ISO from the process that makes it to the one that serves it. The served folder
  # holds only finished <32-hex-nonce>.iso files, readable by anyone who knows the name; the
  # staging folder (0700) holds the rest. Files are copied, because the two may be on different
  # file systems.
  module BootdiskTransfer
    Staged = Struct.new(:nonce, :url, :sha256, :bytes, keyword_init: true)

    class ConfiguredRootError < StandardError; end

    BOOTDISK_URL_UNREACHABLE_REFUSAL =
      N_('The boot disk file cannot be staged for the host to pull: %{url} ' \
         'does not answer a TCP connection from Foreman (%{error}). Check the ' \
         'boot disk pull base URL setting (it overrides the unattended URL for ' \
         'the pull) and that the port it names is listening. Nothing was staged.')

    # Only files of a crashed transfer get this old. Longer than the ticket lives, because the file
    # is written before the ticket.
    JANITOR_MAX_AGE = 5 * 3600

    # A file either matches what stage() writes or it is not the janitor's to delete.
    JANITOR_SERVED_NAME = /\A[0-9a-f]{32}\.iso\z/
    JANITOR_STAGING_NAME = /\Astaging-[0-9a-f]{32}\.(?:iso\.part|json)\z/

    class << self
      attr_accessor :served_root, :staging_root

      def ensure_roots!
        ensure_root!(served_root!, 0o711)
        ensure_root!(staging_root!, 0o700)
      end

      def stage(src, machine: nil)
        served = served_root!
        staging = staging_root!
        base = File.basename(src.to_s)
        raise ArgumentError, format(_('%{src} is not a regular file'), src: src) if base.blank? || !File.file?(src)

        base_url = transfer_url!
        require_url_reachable!(base_url)
        bytes = File.size(src)
        sha256 = Digest::SHA256.file(src).hexdigest
        nonce = SecureRandom.hex(16)
        url = "#{base_url}/#{nonce}.iso"
        tmp = File.join(staging, "staging-#{nonce}.iso.part")
        sidecar = File.join(staging, "staging-#{nonce}.json")
        final = File.join(served, "#{nonce}.iso")

        begin
          FileUtils.cp(src, tmp)
          File.chmod(0o644, tmp)
          # Durability BEFORE visibility: fsync before the rename publishes.
          File.open(tmp, 'rb', &:fsync)
          write_sidecar(sidecar, nonce: nonce, machine: machine, source: base, bytes: bytes, sha256: sha256)
          FileUtils.mv(tmp, final)
        rescue StandardError
          FileUtils.rm_f(tmp)
          # rm_f swallows ENOENT: the sidecar goes whether or not it was written.
          FileUtils.rm_f(sidecar)
          # A cross-filesystem mv can leave a partial file under the final name.
          FileUtils.rm_f(final)
          raise
        end

        Staged.new(nonce: nonce, url: url, sha256: sha256, bytes: bytes)
      end

      # Best-effort; a non-nonce never touches the disk.
      def discard(nonce)
        n = nonce.to_s
        return unless n.match?(/\A[0-9a-f]{32}\z/)

        begin
          served = served_root!
          FileUtils.rm_f(File.join(served, "#{n}.iso"))
        rescue StandardError
          nil
        end
        begin
          staging = staging_root!
          FileUtils.rm_f(File.join(staging, "staging-#{n}.json"))
        rescue StandardError
          nil
        end
      end

      # The pull endpoint's ONE read, gated by the store's own name contract.
      def staged_file(name)
        return nil unless name.to_s.match?(JANITOR_SERVED_NAME)

        path = File.join(served_root!, name.to_s)
        File.file?(path) ? path : nil
      end

      # The janitor: age-only (file MTIME, never the sidecar), so it has no ownership
      # questions and can run blindly. Dormant answers nil, absent roots zero counts.
      def sweep(now: Time.now.utc, max_age: JANITOR_MAX_AGE)
        cutoff = now - max_age
        begin
          served = served_root!
          staging = staging_root!
        rescue ConfiguredRootError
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

      # From FOREMAN'S view only; that the node reaches the URL is what the pull proves.
      def pull_url_reachable?(url)
        uri = URI.parse(url.to_s)
        return false unless %w[http https].include?(uri.scheme)
        return false if uri.host.blank?

        # hostname strips the IPv6 brackets the socket layer refuses; the OS
        # connect timeout closes the socket on every path, timeout included.
        Socket.tcp(uri.hostname, uri.port, connect_timeout: 5, &:close)
        true
      rescue SocketError, SystemCallError, URI::Error
        false
      end

      # The optional certificate pin the host's pull verifies the server against:
      # blank answers nil and fog's own certificate validation stands; a value
      # that is not a SHA-256 thumbprint refuses before the wire rather than
      # silently downgrading to a trust-the-anything pull.
      def ca_thumbprint!
        pin = Setting[:hyperv_bootdisk_pull_ca_thumbprint].to_s.strip
        return nil if pin.empty?
        return pin if pin.match?(/\A\h{64}\z/)

        raise ForemanHyperv::OperationRefused,
              _('The boot disk pull is refused: hyperv_bootdisk_pull_ca_thumbprint is set to a ' \
                'value that is not a SHA-256 certificate thumbprint (64 hex digits), so the host ' \
                'could not be told which certificate to pin. Nothing was staged.')
      end

      private

      def require_url_reachable!(url)
        return if pull_url_reachable?(url)

        raise ForemanHyperv::OperationRefused.new(BOOTDISK_URL_UNREACHABLE_REFUSAL,
                                                  url: ForemanHyperv::Text.sanitize(url),
                                                  error: 'no TCP answer within five seconds')
      end

      def ensure_root!(root, mode)
        return if File.directory?(root)

        missing = []
        node = root
        until File.directory?(node)
          missing << node
          parent = File.dirname(node)
          break if parent == node # reached the filesystem root

          node = parent
        end
        FileUtils.mkdir_p(root)
        # chmod every created component: under a wide umask fresh ancestors would stay 0700.
        missing.each { |dir| chmod_tolerant(dir, mode) }
      end

      def chmod_tolerant(dir, mode)
        File.chmod(mode, dir)
      rescue SystemCallError
        nil
      end

      # lstat first: a symlink is never followed or removed. Unlink races are swallowed but counted.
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

        root.length > 1 ? root.chomp('/') : root
      end

      def staging_root!
        root = (staging_root.presence || Setting[:hyperv_bootdisk_staging_root].to_s).strip
        raise ConfiguredRootError, _('hyperv_bootdisk_staging_root is not configured') if root.blank?

        root.length > 1 ? root.chomp('/') : root
      end

      # The override first: hosts may reach Foreman on a different authority than provisioning.
      def transfer_url!
        base = Setting[:hyperv_bootdisk_pull_base_url].to_s.strip
        base = Setting[:unattended_url].to_s.strip if base.empty?
        if base.empty?
          raise ForemanHyperv::OperationRefused,
                _('The bootdisk transfer is refused: neither the boot disk pull base URL nor the ' \
                  'unattended URL is set, so the host could not be told where to fetch from. ' \
                  'Nothing was staged.')
        end

        enforce_transfer_scheme!(base)
        "#{base.chomp('/')}/bootdisk-pull"
      end

      def enforce_transfer_scheme!(base)
        uri = URI.parse(base)
        return if uri.scheme == 'https'
        unless uri.scheme == 'http'
          raise ForemanHyperv::OperationRefused, _('The boot disk pull URL must use https or http.')
        end

        if Setting[:hyperv_bootdisk_pull_ca_thumbprint].to_s.strip.present?
          raise ForemanHyperv::OperationRefused,
                _('The boot disk pull is refused: hyperv_bootdisk_pull_ca_thumbprint requires an https pull URL.')
        end

        unless Foreman::Cast.to_bool(Setting[:hyperv_bootdisk_allow_http_pull]) == true
          raise ForemanHyperv::OperationRefused,
                _('The boot disk pull is refused: hyperv_bootdisk_allow_http_pull is set to No. ' \
                  'Set hyperv_bootdisk_pull_base_url to an https URL, or set hyperv_bootdisk_allow_http_pull to Yes.')
        end

        Rails.logger.warn("The boot disk is fetched from #{uri.host} over HTTP, which is not encrypted")
      rescue URI::InvalidURIError
        raise ForemanHyperv::OperationRefused, _('The boot disk pull URL is not a valid URL.')
      end

      # Every keyword is a field of the sidecar receipt; an options hash would hide the on-disk shape.
      # rubocop:disable-next Metrics/ParameterLists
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
