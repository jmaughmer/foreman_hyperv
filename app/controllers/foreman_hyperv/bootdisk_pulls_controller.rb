# frozen_string_literal: true

module ForemanHyperv
  # The Hyper-V host's boot-disk pull: one anonymous GET where the one-shot
  # nonce IS the token. This endpoint REPLACES the Apache Alias it used to
  # ride (an EL-only chain of an installer-purged vhost drop-in, a TLS-vhost
  # twin and a foreman-selinux denial): Rails serves the same bytes on every
  # distribution with zero drop-ins and zero semodule (review P1.6).
  #
  # RESUME IS THE POINT OF THIS CLASS. fog's puller survives a dead socket by
  # re-GETting with 'Range: bytes=<written>-' and accepting ONLY 206 to
  # continue (a 200 means "no Range here" and restarts a twenty-minute
  # 3 Mbps body — what the WAN budget refuses to pay). Rails 7.0's send_file
  # has no :range option, so the partial answer is composed here: the one
  # shape the puller sends (open suffix), sliced by a streaming 128 KiB-chunk
  # body. Acceleration stays a deployment decision: a configured
  # config.action_dispatch.x_sendfile_header hands full GETs to the front
  # end; the shipped default streams.
  class BootdiskPullsController < ApplicationController
    CHUNK_SIZE = 131_072

    # The machine pulls with no session, no user, and no taxonomy — core's
    # UnattendedController skip list for the same request: a login redirect
    # would hand the puller's verifier an HTML body where a machine image
    # belongs. The two extra skips answer the OPERATOR's browser posture
    # (missing mail, unconfigured taxonomies) with redirects.
    skip_before_action :require_login, :check_user_enabled, :session_expiry, :update_activity_time,
                       :set_taxonomy, :authorize
    skip_before_action :require_mail, :check_empty_taxonomy
    skip_before_action :verify_authenticity_token

    # GET /bootdisk-pull/<32hex>.iso — the route constraint refuses shapes
    # that cannot be a nonce; the store re-validates against its own contract.
    def show
      path = ForemanHyperv::BootdiskTransfer.staged_file(params[:nonce])
      return head(:not_found) if path.nil?

      offset = resume_offset
      return serve_partial(path, offset) if offset

      send_file(path,
                type: 'application/octet-stream',
                disposition: 'attachment',
                status: :ok)
    rescue ForemanHyperv::BootdiskTransfer::ConfiguredRootError
      # Dormant shelf: 503, not 404 — a 404 would end fog's retry loop.
      head :service_unavailable
    end

    private

    # The one Range shape fog sends on a resume (file_pull.rb: 'bytes=<written>-');
    # anything else is answered whole, which fog reads as "no Range" and restarts.
    def resume_offset
      match = /\Abytes=(\d+)-\z/.match(request.headers['RANGE'].to_s.strip)
      return nil unless match

      offset = match[1].to_i
      offset.positive? ? offset : nil
    end

    # 206 with exactly the missing bytes (Content-Length = size - offset is
    # what fog verifies). At/past EOF is 416: the staged bytes changed.
    def serve_partial(path, offset)
      size = File.size(path)
      if offset >= size
        response.headers['Content-Range'] = "bytes */#{size}"
        return head(:range_not_satisfiable)
      end

      response.headers['Content-Range'] = "bytes #{offset}-#{size - 1}/#{size}"
      response.headers['Content-Length'] = (size - offset).to_s
      response.headers['Content-Disposition'] =
        ActionDispatch::Http::ContentDisposition.format(disposition: 'attachment', filename: File.basename(path))
      response.headers['Content-Transfer-Encoding'] = 'binary'
      partial = File.open(path, 'rb')
      partial.seek(offset, IO::SEEK_SET)
      self.response_body = ChunkedFile.new(partial)
      self.status = 206
    end

    class ChunkedFile
      def initialize(io)
        @io = io
      end

      def each
        while (chunk = @io.read(BootdiskPullsController::CHUNK_SIZE))
          yield chunk
        end
      ensure
        @io.close
      end
    end
  end
end
