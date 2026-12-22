# frozen_string_literal: true

require 'test_helper'
require 'tmpdir'
require 'fileutils'

# The pull endpoint IS the feature's only unauthenticated door: a staged boot
# disk ISO carries the host's provisioning payload, and the 32-hex nonce in
# the URL is the whole secret that lets a machine with no user read it. The
# harness boots Foreman but cannot load Rails' controller-test machinery
# (loading it after the full boot is a superclass clash — see the local CI
# runner's note on rails/test_help), so the action runs the way Metal itself
# dispatches it: a Rack env through controller.action(:show).call — no test
# framework between the env and the bytes. The route shape is asserted off
# the booted route set, the skip list off the declared callback chain.
#
# What the action must answer, exactly as fog's puller verifies it: 200 whole
# for a plain GET; 206 continuing a 'bytes=<written>-' resume with the missing
# slice and a matching Content-Length (fog refuses any other count); 200, not
# 206, for every other Range shape — fog reads a 200 on a resume as "no Range
# here" and restarts, which is the safe reading for shapes this controller
# does not slice; 416 with 'bytes */<size>' for an offset at or past EOF; 404
# for a well-shaped nonce with no file; 503 while the shelf is dormant. The
# streaming body must also be exact ACROSS a 128 KiB chunk boundary — the
# chunked path exists so a 245 MB resume never gathers in the heap, and a
# boundary that loses or duplicates bytes would ride straight onto the host.
ENV['RAILS_ENV'] = 'test'
unless defined?(FOREMAN_BOOT)
  FOREMAN_BOOT = [
    File.expand_path('../../config/environment.rb', __dir__),
    File.expand_path('../../../config/environment.rb', __dir__),
    File.expand_path('../../../../config/environment.rb', __dir__)
  ].find { |path| File.exist?(path) }
end
require FOREMAN_BOOT if FOREMAN_BOOT && !(defined?(Rails) && Rails.application)

class BootdiskPullEndpointTest < ActiveSupport::TestCase
  NONCE = '0123456789abcdef0123456789abcdef'
  OTHER = 'fedcba9876543210fedcba9876543210'
  HTTP_PULL_BASE_URL = 'http://foreman.example.com'

  def setup
    unless FOREMAN_BOOT || (defined?(Rails) && Rails.application)
      skip 'Needs a booted Foreman (rake test:plugins): the action and its route live in the app.'
    end
    begin
      require 'mocha/minitest'
    rescue LoadError
      skip 'mocha is not available outside the Foreman test bundle.'
    end
    skip 'the pull controller is not loaded' unless defined?(ForemanHyperv::BootdiskPullsController)

    @served = Dir.mktmpdir('pull')
    ForemanHyperv::BootdiskTransfer.served_root = @served
  end

  def teardown
    ForemanHyperv::BootdiskTransfer.served_root = nil
    FileUtils.remove_entry(@served) if @served && File.directory?(@served)
  end

  # A staged file at exactly the name stage() writes into the served root.
  def stage_file(bytes: 'BOOTDISK', nonce: NONCE)
    path = File.join(@served, "#{nonce}.iso")
    File.binwrite(path, bytes)
    path
  end

  # Metal's own dispatch path: the action wrapped as a Rack app, called with
  # an env carrying the route's path parameters (recognition is what fills
  # them in production, and the route table has its own test below), the
  # session the session middleware would have placed (Foreman's locale filter
  # and Rails' flash writer both speak the Session API, so the env gets a real
  # ActionDispatch session over an empty store — not a bare hash), and any
  # request headers the case names. Answers [status, headers, body].
  def pull(nonce = NONCE, headers: {})
    env = Rack::MockRequest.env_for("/bootdisk-pull/#{nonce}.iso", method: 'GET')
    request = ActionDispatch::Request.new(env)
    store = Object.new
    def store.load_session(_request)
      [nil, {}]
    end

    def store.session_exists?(_request)
      false
    end
    ActionDispatch::Request::Session::Options.set(
      request, ActionDispatch::Request::Session::Options.new(store, id: nil)
    )
    env['rack.session'] = ActionDispatch::Request::Session.new(store, request)
    env['action_dispatch.request.path_parameters'] =
      { controller: 'foreman_hyperv/bootdisk_pulls', action: 'show', nonce: "#{nonce}.iso" }
    headers.each { |name, value| env["HTTP_#{name.tr('A-Z', 'a-z').tr('-', '_').upcase}"] = value }

    status, response_headers, body = ForemanHyperv::BootdiskPullsController.action(:show).call(env)
    [status, response_headers, body]
  rescue StandardError => e
    flunk "the pull action raised #{e.class}: #{e.message}"
  end

  def pull!(nonce = NONCE, headers: {})
    status, headers_out, body = pull(nonce, headers: headers)
    chunks = []
    # NOT body.map: the response body is ActionDispatch's RackBody — the rack
    # contract is #each, the object is not Enumerable (the cop's rewrite broke
    # every streamed assertion).
    # rubocop:disable-next Style/MapIntoArray
    body.each { |chunk| chunks << chunk }
    body.close if body.respond_to?(:close)
    [status, headers_out, chunks.join]
  end

  # ---- the route -------------------------------------------------------------------

  test 'the route answers exactly the shape stage() writes, and nothing else' do
    # recognize_path is the booted route set's own recognition — assert_routing
    # belongs to Rails' controller-test machinery this harness cannot load.
    recognized = Rails.application.routes.recognize_path("/bootdisk-pull/#{NONCE}.iso")
    assert_equal 'foreman_hyperv/bootdisk_pulls', recognized[:controller]
    assert_equal 'show', recognized[:action]
    assert_equal "#{NONCE}.iso", recognized[:nonce]
    [
      'bootdisk.iso',                         # a human name is not a nonce
      "#{NONCE}.exe",                         # only the staged .iso is nameable
      "#{NONCE.upcase}.iso",                  # uppercase hex is not what SecureRandom.hex writes
      '0123456789abcdef0123456789abcde.iso',  # 31 hex cannot be a 128-bit nonce
      "#{NONCE}deadbeef.iso",                 # longer is not the contract either
      "#{NONCE}.iso/../#{NONCE}.iso" # a traversal probe never reaches code
    ].each do |name|
      assert_raises(ActionController::RoutingError, "#{name} must not be routable") do
        Rails.application.routes.recognize_path("/bootdisk-pull/#{name}")
      end
    end
  end

  test 'the anonymous walk is core\'s unattended skip list, declared as skips' do
    chain = ForemanHyperv::BootdiskPullsController._process_action_callbacks.map(&:filter)
    # The machine pulls with no session, no user and no taxonomy: every
    # user-facing filter must be ABSENT from this controller's chain (the
    # skips remove them here, leaving core's ApplicationController untouched).
    # A filter still in the chain would answer the pull with a login redirect
    # — an HTML body where a machine image should be.
    %i[require_login check_user_enabled session_expiry update_activity_time
       set_taxonomy authorize verify_authenticity_token].each do |filter|
      assert_not_includes chain, filter, "#{filter} must not answer the pull"
    end
  end

  # ---- the whole-file answer ---------------------------------------------------------

  test 'a machine with no user, session or taxonomy pulls the bytes' do
    stage_file

    status, headers, body = pull!

    assert_equal 200, status
    assert_equal 'BOOTDISK', body
    assert_includes headers['Content-Type'].to_s, 'application/octet-stream'
    assert_match(/attachment/, headers['Content-Disposition'].to_s)
    assert_equal 'bytes', headers['Accept-Ranges'],
                 'the puller resumes with a Range header: the whole answer must promise the partial one'
  end

  test 'a well-shaped nonce with no file behind it is a plain 404' do
    stage_file

    status, = pull!(OTHER)

    assert_equal 404, status
  end

  test 'a file vanishing between lookup and serve answers 404, not 500' do
    staged = stage_file
    # A sweep or a discarded ride can unlink the file after staged_file names
    # it: the lookup's answer is a path to nothing. Serving it must be a 404 —
    # fog reads a 500 as a dead shelf and gives up on the pull.
    ForemanHyperv::BootdiskTransfer.stubs(:staged_file).returns(staged.tap { |path| File.delete(path) })

    status, = pull!

    assert_equal 404, status
  end

  test 'a file vanishing under a resume answers 404 too' do
    staged = stage_file(bytes: 'ABCDEFGHIJKLMNOP')
    ForemanHyperv::BootdiskTransfer.stubs(:staged_file).returns(staged.tap { |path| File.delete(path) })

    status, = pull!(headers: { 'RANGE' => 'bytes=4-' })

    assert_equal 404, status, 'the size read before the partial must answer the vanished file as one'
  end

  test 'a dormant shelf answers 503, not 404 — the file may exist and be unserved' do
    stage_file
    ForemanHyperv::BootdiskTransfer.served_root = nil
    Setting.stubs(:[]).with(:hyperv_bootdisk_pull_root).returns('')

    status, = pull!

    assert_equal 503, status,
                 'a 404 tells fog the ride is over; the truth is a deployment that switched the shelf off'
  end

  # ---- the resume contract fog verifies ----------------------------------------------

  test 'a resumed GET is continued with 206 and exactly the missing bytes' do
    stage_file(bytes: 'ABCDEFGHIJKLMNOP') # 16 bytes

    status, headers, body = pull!(headers: { 'RANGE' => 'bytes=4-' })

    assert_equal 206, status
    assert_equal 'EFGHIJKLMNOP', body
    assert_equal '12', headers['Content-Length'],
                 'fog refuses a resume that offers any count other than size minus written'
    assert_equal 'bytes 4-15/16', headers['Content-Range']
    assert_equal 'bytes', headers['Accept-Ranges'],
                 'a resume must keep promising the next resume: the socket may die again'
    assert_includes headers['Content-Type'].to_s, 'application/octet-stream',
                    'a partial answer wearing no content type is answered with whatever default creeps in'
  end

  test 'an offset at or past EOF is 416 with the total size' do
    stage_file(bytes: 'ABCDEFGHIJKLMNOP')

    status, headers, body = pull!(headers: { 'RANGE' => 'bytes=16-' })

    assert_equal 416, status
    assert_equal 'bytes */16', headers['Content-Range'],
                 'the staged bytes the pull is resuming against are gone or changed — say so, do not send zero bytes'
    assert_equal '', body
  end

  test 'Range shapes the puller never sends get a full 200, fog restarts by design' do
    stage_file(bytes: 'ABCDEFGHIJKLMNOP')

    # bytes=0- is a whole-file GET wearing a Range header; a closed range and
    # a multi-range are browser/probe shapes. fog reads any 200 on a resume
    # as "this server does not speak Range" and starts its file over — the
    # safe reading for shapes this controller does not slice.
    ['bytes=0-', 'bytes=2-5', 'bytes=0-3,8-'].each do |header|
      status, _, body = pull!(headers: { 'RANGE' => header })

      assert_equal 200, status, "#{header} must be answered whole"
      assert_equal 'ABCDEFGHIJKLMNOP', body
    end
  end

  test 'the streamed partial reads in chunks, never gathers the whole file' do
    # A body crossing several 128 KiB chunks (fog's buffer size) through the
    # partial path: exact bytes out whatever the chunking in between — the
    # streaming body must neither lose nor duplicate across a chunk boundary.
    payload = 'AB' * 200_000 # 400_000 bytes — three chunks
    stage_file(bytes: payload)

    status, headers, body = pull!(headers: { 'RANGE' => 'bytes=131070-' })

    assert_equal 206, status
    assert_equal payload[131_070..], body
    assert_equal (payload.bytesize - 131_070).to_s, headers['Content-Length']
  end

  test 'the streaming body releases its descriptor when Rack closes it' do
    payload = 'AB' * 200_000
    staged = stage_file(bytes: payload)

    # The rack answer survives the disconnect path: the body carries close,
    # and a second close is answer-free (Rails may hand back a wrapper, so
    # the wrapper's contract is all this leg pins).
    _status, _headers, body = pull(headers: { 'RANGE' => 'bytes=131070-' })
    assert body.respond_to?(:close),
           'Rack calls close on the response body when the client disconnects mid-stream'

    # ActiveSupport's assert_nothing_raised takes no message — the assertion
    # is the block, and a second close must be answer-free, not an IOError
    # (each already closes in its ensure).
    assert_nothing_raised do
      body.close
      body.close
    end

    # The unit-level proof: ChunkedFile is the object that OWNS the descriptor
    # (Rails may buffer or wrap the rack body, hiding it), so its close is
    # asserted on the File itself — release once, tolerant twice.
    stream = ForemanHyperv::BootdiskPullsController::ChunkedFile.new(File.new(staged, 'rb'))
    stream.close
    assert stream.instance_variable_get(:@io).closed?, 'no leaked file descriptor behind a closed ride'
    assert_nothing_raised do
      stream.close
    end
  end

  test 'close after a full drain is answer-free' do
    payload = 'AB' * 200_000
    stage_file(bytes: payload)

    _status, _headers, body = pull(headers: { 'RANGE' => 'bytes=131070-' })
    drained = 0
    body.each { |chunk| drained += chunk.bytesize }

    assert_nothing_raised { body.close }
    assert_equal payload.bytesize - 131_070, drained
  end

  # ---- ForceSslExtension -----------------------------------------------------------

  # The extension prepends onto Foreman::ForceSsl, which the engine only
  # prepends when core defines it; the skip keeps the bare plugin bundle
  # runnable. The helper builds the same request-backed object the prepend
  # receives, so super is core's own allows_http? (normally false here).
  def force_ssl_for(path)
    Foreman::ForceSsl.new(ActionDispatch::Request.new(Rack::MockRequest.env_for(path)))
  end

  # A catch-all keeps unrelated Setting reads from leaking the booted store's
  # values into the three keys this contract pins.
  def stub_pull_security_settings(allow_http_pull: true, ca_thumbprint: '', base_url: HTTP_PULL_BASE_URL,
                                  unattended_url: 'https://foreman.example.com')
    Setting.stubs(:[]).returns('')
    Setting.stubs(:[]).with(:hyperv_bootdisk_allow_http_pull).returns(allow_http_pull)
    Setting.stubs(:[]).with(:hyperv_bootdisk_pull_ca_thumbprint).returns(ca_thumbprint)
    Setting.stubs(:[]).with(:hyperv_bootdisk_pull_base_url).returns(base_url)
    Setting.stubs(:[]).with(:unattended_url).returns(unattended_url)
  end

  test 'the SSL extension allows HTTP only for the configured pull path' do
    skip 'Foreman::ForceSsl is not defined in this boot' unless defined?(Foreman::ForceSsl)
    skip 'the extension is not loaded' unless defined?(ForemanHyperv::ForceSslExtension)
    stub_pull_security_settings
    pull_path = "/bootdisk-pull/#{NONCE}.iso"

    assert force_ssl_for(pull_path).allows_http?,
           'an explicitly configured HTTP pull is exempt from the SSL redirect'

    stub_pull_security_settings(base_url: 'https://foreman.example.com')
    refute force_ssl_for(pull_path).allows_http?, 'an HTTPS pull base URL needs no exemption'

    stub_pull_security_settings(ca_thumbprint: 'a' * 64)
    refute force_ssl_for(pull_path).allows_http?, 'a pinned pull certificate requires HTTPS'

    stub_pull_security_settings(allow_http_pull: false)
    refute force_ssl_for(pull_path).allows_http?, 'the opt-out setting keeps the redirect'

    stub_pull_security_settings
    refute force_ssl_for('/hosts').allows_http?, 'the exemption never leaves the pull path'
  end

  test 'the SSL extension refuses HTTP when the allow setting is not affirmative' do
    skip 'Foreman::ForceSsl is not defined in this boot' unless defined?(Foreman::ForceSsl)
    skip 'the extension is not loaded' unless defined?(ForemanHyperv::ForceSslExtension)
    pull_path = "/bootdisk-pull/#{NONCE}.iso"

    [nil, 'false'].each do |value|
      stub_pull_security_settings(allow_http_pull: value)
      refute force_ssl_for(pull_path).allows_http?, "#{value.inspect} must not exempt the pull from SSL"
    end
  end

  test 'the SSL extension uses the unattended URL only as a fallback' do
    skip 'Foreman::ForceSsl is not defined in this boot' unless defined?(Foreman::ForceSsl)
    skip 'the extension is not loaded' unless defined?(ForemanHyperv::ForceSslExtension)
    pull_path = "/bootdisk-pull/#{NONCE}.iso"

    stub_pull_security_settings(base_url: '', unattended_url: 'http://foreman.example.com')
    assert force_ssl_for(pull_path).allows_http?

    stub_pull_security_settings(base_url: '', unattended_url: 'https://foreman.example.com')
    refute force_ssl_for(pull_path).allows_http?
  end

  test 'the SSL middleware redirects only when the extension requires SSL' do
    skip 'Foreman::ForceSsl is not defined in this boot' unless defined?(Foreman::ForceSsl)
    skip 'the extension is not loaded' unless defined?(ForemanHyperv::ForceSslExtension)
    pull_path = "/bootdisk-pull/#{NONCE}.iso"
    app = ->(_env) { [200, {}, ['ok']] }
    middleware = ActionDispatch::SSL.new(
      app,
      redirect: { exclude: ->(request) { Foreman::ForceSsl.new(request).allows_http? } }
    )

    stub_pull_security_settings
    status, = middleware.call(Rack::MockRequest.env_for(pull_path, method: 'GET'))
    assert_equal 200, status, 'the configured HTTP pull must reach the application'

    stub_pull_security_settings(allow_http_pull: false)
    status, headers, = middleware.call(Rack::MockRequest.env_for(pull_path, method: 'GET'))
    assert_equal 301, status
    assert_includes headers['Location'], 'https://'
  end

  test 'the SSL extension refreshes Foreman settings only for the pull path' do
    skip 'Foreman::ForceSsl is not defined in this boot' unless defined?(Foreman::ForceSsl)
    skip 'the extension is not loaded' unless defined?(ForemanHyperv::ForceSslExtension)
    skip 'Foreman.settings is not available' unless defined?(Foreman) && Foreman.respond_to?(:settings)

    stub_pull_security_settings
    refreshed = false
    Foreman.settings.expects(:load_values).once.with do
      refreshed = true
      Setting.stubs(:[]).with(:hyperv_bootdisk_allow_http_pull).returns(false)
      true
    end
    refute force_ssl_for("/bootdisk-pull/#{NONCE}.iso").allows_http?,
           'the refreshed value must drive the SSL decision'
    assert refreshed

    Foreman.settings.expects(:load_values).never
    refute force_ssl_for('/hosts').allows_http?
  end
end
