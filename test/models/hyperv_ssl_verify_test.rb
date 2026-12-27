# frozen_string_literal: true

require 'test_helper'
require 'active_support/test_case'

# the operator's deliberate opt-out of WinRM certificate verification,
# and the transport refusals' honesty about it. The trust model:
# http composes for any identity; https composes for a hostname a
# certificate can be verified against, which on this platform means an
# explicit hyperv_ca_trust_path (fog's default store does not see the system
# anchors). the contract refused to FORCE verification off on the operator; the contract
# hands the choice to the operator instead — hyperv_ssl_verify defaults to
# true and the fog wire is byte-identical until it is switched off. When it
# is off, hostname verification — the exact thing the opt-out removes — can
# no longer be the reason to refuse, so https composes for any identity the
# way http does. The scheme-sanity refusal is NOT relaxed: the opt-out is
# about certificate trust, not about garbage URLs. The refusal texts (still
# fired while verification is on) must name the opt-out next to the reason,
# so a refused operator is told the lever that exists rather than sold a
# dead end.
ENV['RAILS_ENV'] = 'test'
unless defined?(FOREMAN_BOOT)
  FOREMAN_BOOT = [
    File.expand_path('../../config/environment.rb', __dir__),
    File.expand_path('../../../config/environment.rb', __dir__),
    File.expand_path('../../../../config/environment.rb', __dir__)
  ].find { |path| File.exist?(path) }
end
require FOREMAN_BOOT if FOREMAN_BOOT && !(defined?(Rails) && Rails.application)

require 'fog/hyperv' if FOREMAN_BOOT || (defined?(Rails) && Rails.application)

class HypervSslVerifyTest < ActiveSupport::TestCase
  alias assert_not refute

  CR_HOST = 'node1.example.com'
  CR_URL = "http://#{CR_HOST}:5985/wsman".freeze
  CR_URL_TLS = "https://#{CR_HOST}:5986/wsman".freeze
  OWNER_NODE = 'NODE2'
  NODE_IP = '192.0.2.67'
  NODE_FQDN = 'node2.lab.example.com'
  CA_FILE = '/etc/pki/test-ca/ca.crt'

  def setup
    unless FOREMAN_BOOT || (defined?(Rails) && Rails.application)
      skip 'Needs a booted Foreman (rake test:plugins): these cover model-level transport semantics.'
    end
    begin
      require 'mocha/minitest'
    rescue LoadError
      skip 'mocha is not available outside the Foreman bundle.'
    end
  end

  def node_url(cr, node)
    cr.node_routing.resolve(node, order: %i[override discovery]).endpoint
  end

  def build_cr(url: CR_URL, overrides: nil, ca_trust_path: nil, ssl_verify: :unset)
    cr = ForemanHyperv::Hyperv.new(name: 'test-cr', url: url, user: 'u', password: 'p')
    cr.hyperv_node_overrides = overrides
    cr.hyperv_ca_trust_path = ca_trust_path
    cr.hyperv_ssl_verify = ssl_verify if ssl_verify != :unset
    cr.stubs(:client).returns(Object.new)
    cr
  end

  # ---- the wire: absent unless the operator opted out ----

  # the contract changes NOTHING for a resource that never opted out: the option is
  # not sent at all and fog's own verified default runs — the legacy wire,
  # byte for byte. (Runs at base too: it is the regression guard, not the
  # feature proof.)
  def test_a_resource_that_never_opted_out_reaches_fog_without_the_option
    cr = build_cr
    cr.unstub(:client)
    Fog::Compute.expects(:new).with { |options| !options.key?(:hyperv_ssl_verify) }.returns(Object.new)
    cr.send(:client)
  end

  def test_the_new_resource_defaults_to_verifying
    assert_equal true, ForemanHyperv::Hyperv.new(name: 'test-cr', url: CR_URL, user: 'u',
                                                 password: 'p').hyperv_ssl_verify
  end

  def test_opting_out_puts_the_option_false_on_the_resources_own_client
    cr = build_cr(ssl_verify: false)
    cr.unstub(:client)
    Fog::Compute.expects(:new).with do |options|
      options.key?(:hyperv_ssl_verify) && options[:hyperv_ssl_verify] == false &&
        options[:hyperv_endpoint] == CR_URL
    end.returns(Object.new)
    cr.send(:client)
  end

  # Both composition sites or the opt-out is a lie: the resource's own client
  # runs test_connection and the cluster reads, so an opt-out that reached
  # only the routed clients would fail the very Test Connection it promises.
  def test_opting_out_puts_the_option_false_on_the_per_node_client
    cr = build_cr(overrides: "node2 = #{NODE_IP}", ssl_verify: false)
    Fog::Compute.expects(:new).with do |options|
      options[:hyperv_ssl_verify] == false && options[:hyperv_endpoint] == "http://#{NODE_IP}:5985/wsman"
    end.returns(Object.new)
    cr.send(:client_for_node, OWNER_NODE)
  end

  # The checkbox posts the STRING 'false'; the writer's cast is what the model
  # reads, and the composition decision hangs on it being the real false.
  def test_the_string_false_from_a_form_casts_to_the_opt_out
    cr = build_cr(ssl_verify: 'false')
    assert_equal false, cr.hyperv_ssl_verify, 'the boolean cast must turn the form string into real false'
    cr.unstub(:client)
    Fog::Compute.expects(:new).with { |options| options[:hyperv_ssl_verify] == false }.returns(Object.new)
    cr.send(:client)
  end

  # Opted out AND a trust file named: both ride. The opt-out wins the
  # verification decision, but the plugin does not quietly drop the file.
  def test_opting_out_still_hands_fog_the_trust_path_it_named
    cr = build_cr(ca_trust_path: CA_FILE, ssl_verify: false)
    cr.unstub(:client)
    Fog::Compute.expects(:new).with do |options|
      options[:hyperv_ssl_verify] == false && options[:hyperv_ca_trust_path] == CA_FILE
    end.returns(Object.new)
    cr.send(:client)
  end

  # ---- composition: the opt-out opens exactly what hostname verification
  # was the reason for, and nothing else ----

  def test_opting_out_composes_https_for_an_ipv4_identity
    cr = build_cr(url: CR_URL_TLS, overrides: "node2 = #{NODE_IP}", ssl_verify: false)
    assert_equal "https://#{NODE_IP}:5986/wsman", node_url(cr, OWNER_NODE)
  end

  def test_opting_out_composes_https_without_a_trust_path
    cr = build_cr(url: CR_URL_TLS, overrides: "node2 = #{NODE_FQDN}", ssl_verify: false)
    assert_equal "https://#{NODE_FQDN}:5986/wsman", node_url(cr, OWNER_NODE)
  end

  # Verification ON is the the contract rule, untouched: naming the CA file does
  # NOT rescue an IPv4 identity (the refusal is hostname verification, which
  # a CA file cannot answer for).
  def test_verification_on_still_refuses_the_ipv4_identity_even_with_a_trust_path
    cr = build_cr(url: CR_URL_TLS, overrides: "node2 = #{NODE_IP}", ca_trust_path: CA_FILE)
    error = assert_raises(ForemanHyperv::OperationRefused) { node_url(cr, OWNER_NODE) }
    assert_includes error.message.downcase, 'hostname'
  end

  # The opt-out is about certificate trust, not URL sanity: an unvalidated
  # scheme stays refused while verification is off.
  def test_opting_out_does_not_bend_the_scheme_sanity_refusal
    cr = build_cr(url: 'ftp://node1.example.com/wsman', overrides: "node2 = #{NODE_FQDN}",
                  ssl_verify: false)
    assert_raises(ForemanHyperv::OperationRefused) { node_url(cr, OWNER_NODE) }
  end

  # ---- the refusal texts (fired while verification is ON): the opt-out is
  # named next to the reason, so the text never sells a dead end ----

  def test_the_https_ip_refusal_names_the_opt_out_next_to_the_hostname_reason
    cr = build_cr(url: CR_URL_TLS, overrides: "node2 = #{NODE_IP}")
    error = assert_raises(ForemanHyperv::OperationRefused) { node_url(cr, OWNER_NODE) }
    assert_includes error.message.downcase, 'hostname', 'the the contract reason stays stated'
    assert_includes error.message, 'hyperv_ssl_verify',
                    'the text that once called the opt-out "not this plugin\'s choice" must now ' \
                    'name it as the operator\'s lever'
  end

  def test_the_https_no_trust_refusal_names_the_opt_out_next_to_the_ca_attribute
    cr = build_cr(url: CR_URL_TLS, overrides: "node2 = #{NODE_FQDN}")
    error = assert_raises(ForemanHyperv::OperationRefused) { node_url(cr, OWNER_NODE) }
    assert_includes error.message, 'hyperv_ca_trust_path', 'the the contract reason stays stated'
    assert_includes error.message, 'hyperv_ssl_verify',
                    'naming the CA file is not the only lever left, so the text must say so'
  end

  # The scheme refusal enumerates what composes; the opt-out is now part of
  # that enumeration.
  def test_the_scheme_refusal_enumerates_the_opt_out_as_part_of_what_composes
    cr = build_cr(url: 'ftp://node1.example.com/wsman', overrides: "node2 = #{NODE_FQDN}")
    error = assert_raises(ForemanHyperv::OperationRefused) { node_url(cr, OWNER_NODE) }
    assert_includes error.message, 'hyperv_ssl_verify'
  end

  # ---- the hypervisor read's key: every connection dial moves it, no secret rides it ----

  # The key must answer without a dial: the strict double below dies on any
  # client call at all, so a green test is itself the zero-WinRM proof.
  def test_every_connection_dial_the_wire_reads_moves_the_hypervisor_key
    base = build_cr.send(:hypervisor_cache_key).to_s

    flipped = build_cr(ssl_verify: false)
    refute_includes flipped.send(:hypervisor_cache_key).to_s, base[10..],
                    'flipping the verification opt-out must read live, not ride the old entry'
    refute_equal base, flipped.send(:hypervisor_cache_key).to_s

    trusted = build_cr(ca_trust_path: CA_FILE)
    refute_equal base, trusted.send(:hypervisor_cache_key).to_s,
                 'a CA file changes what the same endpoint answer means'

    certified = build_cr
    certified.hyperv_client_cert = '/etc/pki/test-ca/client.crt'
    refute_equal base, certified.send(:hypervisor_cache_key).to_s,
                 'a client certificate is a different identity at the same url'
  end

  def test_the_key_carries_no_secret_digest_and_answered_it_costs_no_dial
    cr = build_cr
    digest = Digest::SHA256.hexdigest("#{CR_URL}|u|p")

    key = cr.send(:hypervisor_cache_key).to_s

    refute_includes key, digest,
                    'a cache-key listing must never be a password oracle'
    refute_includes key, 'u|p'
  end

  # ---- explicit Test Connection: the click reads live ----

  def test_a_fresh_connection_error_dials_past_a_warm_cache_and_rewarms_it
    cr = build_cr
    live = { name: 'NODE2' }
    hosts = stub('hosts')
    hosts.stubs(:first).returns(stub(attributes: live))
    cr.stubs(:client).returns(stub(hosts: hosts))
    # The cache holds a warm answer for this very key: fresh must still dial,
    # and the live answer must go back under the key.
    cr.stubs(:hypervisor_attributes).returns({ name: 'STALE-NODE' })
    cache = stub('compute resource cache', cache_enabled?: true)
    cache.expects(:write).with(cr.send(:hypervisor_cache_key), live)
    cr.stubs(:cache).returns(cache)

    assert_nil cr.connection_error(fresh: true)
  end

  def test_a_forced_connectivity_test_on_a_dead_host_reports_the_error_live
    cr = build_cr
    cr.stubs(:client).returns(stub(hosts: []))
    cr.stubs(:cache).returns(stub('compute resource cache', cache_enabled?: true))
    cr.stubs(:connection_properties_valid?).returns(true)
    cr.stubs(:new_record?).returns(false)
    cr.stubs(:changed?).returns(false)
    errors = mock('errors')
    errors.expects(:any?).returns(false)
    errors.expects(:add).with(:base, kind_of(String))
    cr.stubs(:errors).returns(errors)

    cr.validate_connectivity(force: true)
  end
end
