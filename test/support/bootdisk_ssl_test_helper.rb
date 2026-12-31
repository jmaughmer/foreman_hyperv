# frozen_string_literal: true

module BootdiskSslTestHelper
  SSL_NONCE = '0123456789abcdef0123456789abcdef'
  HTTP_PULL_BASE_URL = 'http://foreman.example.com'

  def ssl_pull_path
    "/bootdisk-pull/#{SSL_NONCE}.iso"
  end

  def force_ssl_for(path)
    Foreman::ForceSsl.new(ActionDispatch::Request.new(Rack::MockRequest.env_for(path)))
  end

  def stub_pull_security_settings(allow_http_pull: true, ca_thumbprint: '', base_url: HTTP_PULL_BASE_URL,
                                  unattended_url: 'https://foreman.example.com')
    Setting.stubs(:[]).returns('')
    Setting.stubs(:[]).with(:hyperv_bootdisk_allow_http_pull).returns(allow_http_pull)
    Setting.stubs(:[]).with(:hyperv_bootdisk_pull_ca_thumbprint).returns(ca_thumbprint)
    Setting.stubs(:[]).with(:hyperv_bootdisk_pull_base_url).returns(base_url)
    Setting.stubs(:[]).with(:unattended_url).returns(unattended_url)
  end

  def test_the_ssl_extension_allows_http_only_for_the_configured_pull_path
    skip 'Foreman::ForceSsl is not defined in this boot' unless defined?(Foreman::ForceSsl)
    skip 'the extension is not loaded' unless defined?(ForemanHyperv::ForceSslExtension)
    stub_pull_security_settings

    assert force_ssl_for(ssl_pull_path).allows_http?,
           'an explicitly configured HTTP pull must be exempt from the SSL redirect'

    stub_pull_security_settings(base_url: 'https://foreman.example.com')
    refute force_ssl_for(ssl_pull_path).allows_http?, 'an HTTPS pull base URL needs no exemption'

    stub_pull_security_settings(ca_thumbprint: 'a' * 64)
    refute force_ssl_for(ssl_pull_path).allows_http?, 'a pinned pull certificate requires HTTPS'

    stub_pull_security_settings(allow_http_pull: false)
    refute force_ssl_for(ssl_pull_path).allows_http?, 'the opt-out setting keeps the redirect'

    stub_pull_security_settings
    refute force_ssl_for('/hosts').allows_http?, 'the exemption never leaves the pull path'
  end

  def test_the_ssl_extension_refuses_http_when_the_allow_setting_is_not_affirmative
    skip 'Foreman::ForceSsl is not defined in this boot' unless defined?(Foreman::ForceSsl)
    skip 'the extension is not loaded' unless defined?(ForemanHyperv::ForceSslExtension)

    [nil, 'false'].each do |value|
      stub_pull_security_settings(allow_http_pull: value)
      refute force_ssl_for(ssl_pull_path).allows_http?, "#{value.inspect} must not exempt the pull from SSL"
    end
  end

  def test_the_ssl_extension_uses_the_unattended_url_only_as_a_fallback
    skip 'Foreman::ForceSsl is not defined in this boot' unless defined?(Foreman::ForceSsl)
    skip 'the extension is not loaded' unless defined?(ForemanHyperv::ForceSslExtension)

    stub_pull_security_settings(base_url: '', unattended_url: 'http://foreman.example.com')
    assert force_ssl_for(ssl_pull_path).allows_http?

    stub_pull_security_settings(base_url: '', unattended_url: 'https://foreman.example.com')
    refute force_ssl_for(ssl_pull_path).allows_http?
  end

  def test_the_ssl_middleware_redirects_only_when_the_extension_requires_ssl
    skip 'Foreman::ForceSsl is not defined in this boot' unless defined?(Foreman::ForceSsl)
    skip 'the extension is not loaded' unless defined?(ForemanHyperv::ForceSslExtension)
    app = ->(_env) { [200, {}, ['ok']] }
    middleware = ActionDispatch::SSL.new(
      app,
      redirect: { exclude: ->(request) { Foreman::ForceSsl.new(request).allows_http? } }
    )

    stub_pull_security_settings
    status, = middleware.call(Rack::MockRequest.env_for(ssl_pull_path, method: 'GET'))
    assert_equal 200, status, 'the configured HTTP pull must reach the application'

    stub_pull_security_settings(allow_http_pull: false)
    status, headers, = middleware.call(Rack::MockRequest.env_for(ssl_pull_path, method: 'GET'))
    assert_equal 301, status
    assert_includes headers['Location'], 'https://'
  end

  def test_the_ssl_extension_refreshes_foreman_settings_only_for_the_pull_path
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
    refute force_ssl_for(ssl_pull_path).allows_http?, 'the refreshed value must drive the SSL decision'
    assert refreshed

    Foreman.settings.expects(:load_values).never
    refute force_ssl_for('/hosts').allows_http?
  end
end
