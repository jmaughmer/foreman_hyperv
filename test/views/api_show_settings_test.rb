# frozen_string_literal: true

require 'test_helper'
require 'active_support/test_case'

# The API's own answer for a Hyper-V resource. Core renders the provider
# partial with the compute resource record — which is this provider's model —
# so every serialized-attrs setting must answer as a plain attribute, and the
# key passphrase must not: a settings list that leaks the secret of a
# certificate transport on every GET is the same mistake as answering the
# resource password.
ENV['RAILS_ENV'] = 'test'
unless defined?(FOREMAN_BOOT)
  FOREMAN_BOOT = [
    File.expand_path('../../config/environment.rb', __dir__),
    File.expand_path('../../../config/environment.rb', __dir__),
    File.expand_path('../../../../config/environment.rb', __dir__)
  ].find { |path| File.exist?(path) }
end
require FOREMAN_BOOT if FOREMAN_BOOT && !(defined?(Rails) && Rails.application)

class ApiShowSettingsTest < ActiveSupport::TestCase
  def setup
    skip 'Needs a booted Foreman (rake test:plugins): this renders the shipped RABL.' \
      unless FOREMAN_BOOT || (defined?(Rails) && Rails.application)
  end

  def build_cr
    cr = ForemanHyperv::Hyperv.new(name: 'test-cr', url: 'http://hv.example:5985/wsman', user: 'u', password: 'p')
    cr.hyperv_transport = 'kerberos'
    cr.hyperv_realm = 'EXAMPLE'
    cr.hyperv_service = 'WSMAN'
    cr.hyperv_client_cert = '/etc/foreman/client.crt'
    cr.hyperv_client_key = '/etc/foreman/client.key'
    cr.hyperv_key_pass = 'a-passphrase-that-must-not-travel'
    cr.hyperv_operation_timeout = 120
    cr.hyperv_receive_timeout = 180
    cr.hyperv_cache_ttl_seconds = 600
    cr.hyperv_ssl_verify = false
    cr.hyperv_ca_trust_path = '/etc/pki/ca-trust/ca.pem'
    cr.hyperv_node_overrides = 'hv2.example = 198.51.100.12'
    cr.hyperv_console_overrides = 'hv2.example = 198.51.100.22:2180'
    cr.hyperv_management_mode = 'scvmm'
    cr.hyperv_scvmm_server = 'vmm.example.com'
    cr.hyperv_scvmm_port = '8100'
    cr.hyperv_scvmm_job_timeout = '45'
    cr
  end

  # Rendering core's show drags in the taxonomies partial, whose scoping asks
  # the session who is looking; the render happens with no session at all, so
  # the test wears an unsaved admin for the duration of the render.
  def render_show(cr = build_cr)
    was = User.current
    User.current = User.new(login: 'api-tester', admin: true)
    ApplicationController.render(
      template: 'api/v2/compute_resources/show',
      formats: [:json],
      assigns: { compute_resource: cr }
    )
  ensure
    User.current = was
  end

  def rendered
    # The real consumer chain: core's show extends main, and main renders the
    # provider partial with the resource as its object. Rendering the provider
    # partial alone would not prove the chain — RABL takes the object from the
    # parent there, never from the file name.
    JSON.parse(render_show)
  end

  def test_every_setting_the_resource_holds_answers_on_the_api
    json = rendered

    assert_equal 'kerberos', json['hyperv_transport']
    assert_equal 'EXAMPLE', json['hyperv_realm']
    assert_equal 'WSMAN', json['hyperv_service']
    assert_equal '/etc/foreman/client.crt', json['hyperv_client_cert']
    assert_equal '/etc/foreman/client.key', json['hyperv_client_key']
    assert_equal 120, json['hyperv_operation_timeout']
    assert_equal 180, json['hyperv_receive_timeout']
    assert_equal 600, json['hyperv_cache_ttl_seconds']
    assert_equal false, json['hyperv_ssl_verify']
    assert_equal '/etc/pki/ca-trust/ca.pem', json['hyperv_ca_trust_path']
    assert_equal 'hv2.example = 198.51.100.12', json['hyperv_node_overrides']
    assert_equal 'hv2.example = 198.51.100.22:2180', json['hyperv_console_overrides']
    assert_equal 'scvmm', json['hyperv_management_mode']
    assert_equal 'vmm.example.com', json['hyperv_scvmm_server']
    assert_equal 8100, json['hyperv_scvmm_port']
    assert_equal 45, json['hyperv_scvmm_job_timeout']
    assert_equal 'hyperv', json['display_type']
    assert_equal false, json['set_console_password']
  end

  def test_the_key_passphrase_never_leaves_the_host
    body = render_show

    assert_not_includes body, 'a-passphrase-that-must-not-travel',
                        'the rendered answer carries the passphrase nowhere'
    assert_not_includes JSON.parse(body).keys, 'hyperv_key_pass'
  end

  # UI + API parity: the direct resource answers the SAME keys (blank, the
  # mode's default standing aside) — the settings surface is identical in both
  # modes, only the values differ.
  def test_a_direct_resource_answers_the_same_four_settings_keys
    cr = ForemanHyperv::Hyperv.new(name: 'direct-cr', url: 'http://hv.example:5985/wsman',
                                   user: 'u', password: 'p')
    json = JSON.parse(render_show(cr))

    assert json.key?('hyperv_management_mode'), 'the mode key answers in direct mode too'
    assert_nil json['hyperv_management_mode']
    assert_nil json['hyperv_scvmm_server']
    assert_nil json['hyperv_scvmm_port']
    assert_nil json['hyperv_scvmm_job_timeout']
    assert json.key?('hyperv_console_overrides')
    assert_nil json['hyperv_console_overrides']
    assert_equal 'hyperv', json['display_type']
    assert_equal false, json['set_console_password']
  end
end
