# frozen_string_literal: true

module ForemanHyperv
  # Serves boot-disk ISOs to Hyper-V hosts via one-shot nonce URLs. Supports
  # HTTP Range resume (fog sends bytes=<offset>-) with 206 partial responses.
  class BootdiskPullsController < ApplicationController
    CHUNK_SIZE = 131_072

    skip_before_action :require_login, :check_user_enabled, :session_expiry, :update_activity_time,
                       :set_taxonomy, :authorize
    skip_before_action :require_mail, :check_empty_taxonomy
    skip_before_action :verify_authenticity_token

    def show
      path = ForemanHyperv::BootdiskTransfer.staged_file(params[:nonce])
      return head(:not_found) if path.nil? || File.symlink?(path)

      offset = resume_offset
      return serve_partial(path, offset) if offset

      response.headers['Accept-Ranges'] = 'bytes'
      send_file(path,
                type: 'application/octet-stream',
                disposition: 'attachment',
                status: :ok)
    rescue ForemanHyperv::BootdiskTransfer::ConfiguredRootError
      head :service_unavailable
    rescue Errno::ENOENT, Errno::ELOOP, ActionController::MissingFile
      # The file can be deleted after the lookup. The transfer needs a 404 for it, not a 500.
      head :not_found
    end

    private

    # Matches the only Range shape fog sends on resume: bytes=<written>-.
    def resume_offset
      match = /\Abytes=(\d+)-\z/.match(request.headers['RANGE'].to_s.strip)
      return nil unless match

      offset = match[1].to_i
      offset.positive? ? offset : nil
    end

    # 206 with the missing bytes; at/past EOF is 416.
    def serve_partial(path, offset)
      return head(:not_found) if File.symlink?(path)

      size = File.size(path)
      if offset >= size
        response.headers['Content-Range'] = "bytes */#{size}"
        return head(:range_not_satisfiable)
      end

      response.headers['Accept-Ranges'] = 'bytes'
      response.content_type = 'application/octet-stream'
      response.headers['Content-Range'] = "bytes #{offset}-#{size - 1}/#{size}"
      response.headers['Content-Length'] = (size - offset).to_s
      response.headers['Content-Disposition'] =
        ActionDispatch::Http::ContentDisposition.format(disposition: 'attachment', filename: File.basename(path))
      response.headers['Content-Transfer-Encoding'] = 'binary'
      partial = File.new(path, File::RDONLY | File::NOFOLLOW | File::BINARY)
      begin
        partial.seek(offset, IO::SEEK_SET)
      rescue StandardError
        partial.close
        raise
      end
      self.response_body = ChunkedFile.new(partial)
      self.status = 206
    end

    class ChunkedFile
      def initialize(stream)
        @io = stream
      end

      def each
        while (chunk = @io.read(BootdiskPullsController::CHUNK_SIZE))
          yield chunk
        end
      ensure
        @io.close unless @io.closed?
      end

      def close
        @io.close unless @io.closed?
      end
    end
  end
end
