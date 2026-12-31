# frozen_string_literal: true

require 'test_helper'
require 'active_support/test_case'

# the TransportSettings contract: what the resource dials with, and what it
# refuses to be configured as. This suite pins the three defects the review
# found on this module:
#
#   1. the client-key passphrase survived only as long as every save re-sent
#      it: the edit form renders the password field empty and submits it on
#      every save, and the writer stored the blank — one unrelated edit wiped
#      the passphrase and the next dial could not decrypt the key. A blank
#      submission now preserves what is stored; an explicit clear control
#      removes it; a clear contradicted by a freshly entered passphrase in the
#      same save is refused rather than resolved by assignment order;
#   2. the passphrase rides core's own encryption (EncryptValue's
#      encrypt_field/decrypt_field — the same mechanism that encrypts
#      ComputeResource#password), stored inside attrs with core's prefix; a
#      legacy plaintext value is accepted on read and re-encrypted on the next
#      write, so the upgrade migrates it without the operator touching the
#      field;
#   3. the numeric settings refused nothing they could not parse: "90s" saved
#      as 90 and "abc" saved as 0, and the validation error blamed the repaired
#      value instead of what the operator typed. Non-integer input now rides
#      through verbatim and the validators refuse it verbatim.
#
# The shared absolute-path refusal (C20) is pinned for all three fields by one
# wording, so the CA file and a certificate transport's pair cannot drift.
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

class HypervTransportSettingsTest < ActiveSupport::TestCase
  alias assert_not refute

  CR_HOST = 'node1.example.com'
  CR_URL = "http://#{CR_HOST}:5985/wsman".freeze
  # A fixed 64-byte key for the encryption assertions; the real deployment's
  # key comes from ENCRYPTION_KEY / EncryptionKey exactly as core's own does.
  TEST_KEY = 'a1b2c3d4e5f6g7h8i9j0k1l2m3n4o5p6q7r8s9t0u1v2w3x4y5z6a7b8c9d0e1f'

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

  def build_cr(key: TEST_KEY)
    cr = ForemanHyperv::Hyperv.new(name: 'test-cr', url: CR_URL, user: 'u', password: 'p')
    cr.stubs(:client).returns(Object.new)
    cr.stubs(:encryption_key).returns(key)
    cr
  end

  # ---- 1. the passphrase survives the edits it must survive ------------------

  def test_a_blank_submission_preserves_the_stored_passphrase
    cr = build_cr
    cr.hyperv_key_pass = 'key-pass-1'

    cr.hyperv_key_pass = ''

    assert_equal 'key-pass-1', cr.hyperv_key_pass,
                 'the edit form submits the field empty on every save; a blank is ' \
                 '"untouched", never "clear" — the clear control exists for that'
  end

  def test_a_blank_submission_with_nothing_stored_stores_nothing
    cr = build_cr

    cr.hyperv_key_pass = ''

    assert_nil cr.hyperv_key_pass
    assert_nil cr.attrs[:hyperv_key_pass]
  end

  def test_a_clear_checkbox_removes_the_stored_passphrase
    cr = build_cr
    cr.hyperv_key_pass = 'key-pass-1'
    cr.hyperv_key_pass = ''
    cr.hyperv_clear_key_pass = '1'

    cr.valid?

    assert_nil cr.hyperv_key_pass
    assert_empty cr.errors[:hyperv_key_pass]
  end

  def test_a_clear_contradicted_by_a_new_passphrase_is_refused_not_resolved_by_order
    cr = build_cr
    cr.hyperv_key_pass = 'key-pass-1'

    # Either assignment order lands on the same verdict: the hook runs after
    # every writer, so what this save submitted — not when — decides.
    cr.hyperv_clear_key_pass = '1'
    cr.hyperv_key_pass = 'key-pass-2'

    # The refusal blocks the write: the passphrase at rest is untouched by a
    # save that never lands (the in-memory attrs are the submission's, as any
    # failed validation's are).
    assert_not cr.save
    assert_includes cr.errors[:hyperv_key_pass].join, 'clearing the stored passphrase'
  end

  def test_a_new_passphrase_replaces_the_stored_one
    cr = build_cr
    cr.hyperv_key_pass = 'key-pass-1'

    cr.hyperv_key_pass = 'key-pass-2'

    assert_equal 'key-pass-2', cr.hyperv_key_pass
  end

  def test_the_clear_control_is_never_rendered_checked
    cr = build_cr

    assert_equal false, cr.hyperv_clear_key_pass,
                 'checkbox_f reads the object: the control starts unchecked and is ' \
                 'submission-only'
  end

  # ---- 2. the passphrase rides core's encryption ------------------------------

  def test_the_stored_passphrase_is_encrypted_and_reads_back_plain
    cr = build_cr
    cr.hyperv_key_pass = 'key-pass-1'

    stored = cr.attrs[:hyperv_key_pass]
    assert stored.start_with?('encrypted-'),
           'the value at rest carries core\'s encryption prefix — the same ' \
           'mechanism that encrypts the resource\'s own password column'
    assert_equal 'key-pass-1', cr.hyperv_key_pass,
                 'the reader decrypts: the dial and the fingerprint read the plaintext'
  end

  def test_a_legacy_plaintext_value_is_accepted_and_re_encrypted_on_the_next_write
    cr = build_cr
    cr.attrs[:hyperv_key_pass] = 'legacy-plain'
    assert_equal 'legacy-plain', cr.hyperv_key_pass,
                 'a pre-upgrade plaintext value reads as-is until it is rewritten'

    cr.hyperv_key_pass = ''

    assert cr.attrs[:hyperv_key_pass].to_s.start_with?('encrypted-'),
           'the next write migrates the legacy value without the operator touching the field'
    assert_equal 'legacy-plain', cr.hyperv_key_pass
  end

  def test_without_a_key_the_passphrase_stays_usable_in_plaintext
    cr = build_cr(key: nil)
    cr.hyperv_key_pass = 'key-pass-1'

    assert_equal 'key-pass-1', cr.hyperv_key_pass,
                 'no encryption key: core\'s own mechanism passes the value through — ' \
                 'the dial keeps working exactly as before'
  end

  # ---- 3. the numeric settings refuse verbatim ---------------------------------

  def test_a_non_integer_wait_is_stored_verbatim_and_refused_verbatim
    cr = build_cr
    cr.hyperv_operation_timeout = '90s'

    assert_equal '90s', cr.attrs[:hyperv_operation_timeout], 'the repair never happens'
    refute cr.valid?
    assert_includes cr.errors[:hyperv_operation_timeout].join, '90s is not a wait in seconds'
  end

  def test_an_unparseable_wait_blames_what_the_operator_typed
    cr = build_cr
    cr.hyperv_operation_timeout = 'abc'

    refute cr.valid?
    assert_includes cr.errors[:hyperv_operation_timeout].join, 'abc is not a wait in seconds',
                    'the error names "abc", not the 0 that .to_i used to repair it into'
  end

  def test_a_whole_seconds_wait_rides_as_an_integer_and_validates
    cr = build_cr
    cr.hyperv_operation_timeout = '90'
    cr.hyperv_receive_timeout = '120'

    assert_equal 90, cr.attrs[:hyperv_operation_timeout]
    assert cr.valid?
  end

  def test_a_blank_wait_stands_aside_for_the_default
    cr = build_cr

    cr.hyperv_operation_timeout = ''

    assert_nil cr.attrs[:hyperv_operation_timeout]
  end

  def test_a_non_integer_cache_ttl_is_refused_verbatim
    cr = build_cr
    cr.hyperv_cache_ttl_seconds = '30s'

    refute cr.valid?
    assert_includes cr.errors[:hyperv_cache_ttl_seconds].join, '30s is not a lifetime in seconds'
  end

  def test_the_receive_wait_still_must_outlive_the_operation_wait
    cr = build_cr
    cr.hyperv_operation_timeout = '120'
    cr.hyperv_receive_timeout = '90'

    refute cr.valid?
    assert_includes cr.errors[:hyperv_receive_timeout].join, 'does not exceed the operation wait'
  end

  # ---- C20: one shape test and one wording for every path field ----------------

  def test_every_absolute_path_field_refuses_with_one_wording
    cr = build_cr
    cr.hyperv_ca_trust_path = 'etc/relative.crt'
    cr.hyperv_client_cert = 'client.crt'
    cr.hyperv_client_key = 'key.pem'

    refute cr.valid?

    wording = 'is not a plain absolute path (no spaces, no backticks, no subshell characters, ' \
              'no .. segments) — refused, not repaired'
    %i[hyperv_ca_trust_path hyperv_client_cert hyperv_client_key].each do |field|
      assert_includes cr.errors[field].join, wording, "#{field} refuses with the shared wording"
    end
  end

  def test_a_traversal_segment_is_refused_like_a_relative_path
    cr = build_cr
    cr.hyperv_ca_trust_path = '/etc/pki/../secrets/ca.crt'

    refute cr.valid?
    assert_includes cr.errors[:hyperv_ca_trust_path].join, 'not a plain absolute path'
  end

  def test_a_client_certificate_needs_an_https_url
    cr = build_cr
    cr.url = 'http://node1.example.com:5985/wsman'
    cr.hyperv_client_cert = '/etc/pki/test-ca/client.crt'

    refute cr.valid?
    assert_includes cr.errors[:hyperv_client_cert].join, 'https'
  end

  def test_a_plain_absolute_path_passes_all_three_fields
    cr = build_cr
    cr.url = 'https://node1.example.com:5986/wsman'
    cr.hyperv_ca_trust_path = '/etc/pki/test-ca/ca.crt'
    cr.hyperv_client_cert = '/etc/pki/test-ca/client.crt'
    cr.hyperv_client_key = '/etc/pki/test-ca/client.key'

    assert cr.valid?
  end
end
