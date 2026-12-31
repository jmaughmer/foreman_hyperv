# frozen_string_literal: true

require 'test_helper'
require 'active_support/test_case'

# The SCVMM settings contract: the four management-mode keys the resource
# stores in attrs, the validators that refuse them verbatim (never repair),
# and the two seams that keep the mode from leaking into the data plane —
# scvmm_fog_options (empty in direct mode, the three fog keys in SCVMM mode)
# and the primary-only attachment of fog_client_options. The fingerprint legs
# pin that a mode/server/port edit invalidates every cached answer.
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

class HypervScvmmSettingsTest < ActiveSupport::TestCase
  alias assert_not refute

  CR_URL = 'http://hv.example:5985/wsman'

  def setup
    unless FOREMAN_BOOT || (defined?(Rails) && Rails.application)
      skip 'Needs a booted Foreman (rake test:plugins): these cover model-level SCVMM semantics.'
    end
    begin
      require 'mocha/minitest'
    rescue LoadError
      skip 'mocha is not available outside the Foreman bundle.'
    end
  end

  def build_cr
    cr = ForemanHyperv::Hyperv.new(name: 'test-cr', url: CR_URL, user: 'u', password: 'p')
    cr.stubs(:client).returns(Object.new)
    cr
  end

  # ---- the writers normalize, the readers answer --------------------------------

  def test_a_blank_mode_is_the_direct_mode
    cr = build_cr
    assert_nil cr.hyperv_management_mode
    assert_not cr.scvmm_management?
  end

  def test_the_mode_writer_downcases_a_string_form
    cr = build_cr
    cr.hyperv_management_mode = 'SCVMM'
    assert_equal 'scvmm', cr.hyperv_management_mode
    assert cr.scvmm_management?
  end

  def test_a_blank_server_and_port_stand_aside_for_the_fog_defaults
    cr = build_cr
    cr.hyperv_management_mode = 'scvmm'
    cr.hyperv_scvmm_server = ''
    cr.hyperv_scvmm_port = ''
    assert_nil cr.hyperv_scvmm_server
    assert_nil cr.hyperv_scvmm_port
  end

  # ---- scvmm_fog_options: the data plane never changes shape ---------------------

  def test_scvmm_fog_options_is_empty_in_direct_mode
    cr = build_cr
    assert_empty cr.scvmm_fog_options
  end

  def test_scvmm_fog_options_carries_the_three_keys_in_scvmm_mode
    cr = build_cr
    cr.hyperv_management_mode = 'scvmm'
    cr.hyperv_scvmm_server = 'vmm.example.com'
    cr.hyperv_scvmm_port = '8101'

    options = cr.scvmm_fog_options

    assert_equal :scvmm, options[:hyperv_management_mode]
    assert_equal 'vmm.example.com', options[:hyperv_scvmm_server]
    assert_equal 8101, options[:hyperv_scvmm_port]
  end

  def test_scvmm_fog_options_falls_to_the_documented_defaults
    cr = build_cr
    cr.hyperv_management_mode = 'scvmm'

    options = cr.scvmm_fog_options

    assert_equal 'localhost', options[:hyperv_scvmm_server]
    assert_equal ForemanHyperv::ScvmmSettings::SCVMM_DEFAULT_PORT, options[:hyperv_scvmm_port]
  end

  def test_fog_client_options_attaches_scvmm_to_the_primary_client_only
    cr = build_cr
    cr.hyperv_management_mode = 'scvmm'
    cr.hyperv_scvmm_server = 'vmm.example.com'

    primary = cr.fog_client_options(CR_URL, primary: true)
    node = cr.fog_client_options('http://node.example:5985/wsman')

    assert_equal :scvmm, primary[:hyperv_management_mode]
    assert_equal 'vmm.example.com', primary[:hyperv_scvmm_server]
    assert_equal ForemanHyperv::ScvmmSettings::SCVMM_DEFAULT_PORT, primary[:hyperv_scvmm_port]
    assert_not_includes node.keys, :hyperv_management_mode
    assert_not_includes node.keys, :hyperv_scvmm_server
    assert_not_includes node.keys, :hyperv_scvmm_port
  end

  # ---- the fingerprint rides the mode, so an edit invalidates every cache --------

  def test_each_scvmm_key_participates_in_the_connection_fingerprint
    cr = build_cr
    base = cr.send(:connection_fingerprint)

    cr.hyperv_management_mode = 'scvmm'
    assert_not_equal base, cr.send(:connection_fingerprint), 'a mode switch reads live'

    after_mode = cr.send(:connection_fingerprint)
    cr.hyperv_scvmm_server = 'vmm.example.com'
    assert_not_equal after_mode, cr.send(:connection_fingerprint), 'a server edit reads live'

    after_server = cr.send(:connection_fingerprint)
    cr.hyperv_scvmm_port = '8101'
    assert_not_equal after_server, cr.send(:connection_fingerprint), 'a port edit reads live'
  end

  # ---- the validators refuse verbatim --------------------------------------------

  def test_a_mode_that_is_neither_direct_nor_scvmm_is_refused
    cr = build_cr
    cr.hyperv_management_mode = 'vmware'

    refute cr.valid?
    assert_includes cr.errors[:hyperv_management_mode].join, 'vmware'
  end

  def test_a_direct_or_scvmm_mode_validates
    cr = build_cr
    cr.hyperv_management_mode = 'scvmm'
    assert cr.valid?
  end

  def test_a_server_that_is_not_one_host_is_refused_verbatim
    cr = build_cr
    cr.hyperv_management_mode = 'scvmm'
    cr.hyperv_scvmm_server = 'http://vmm.example.com/path'

    refute cr.valid?
    assert_includes cr.errors[:hyperv_scvmm_server].join, 'not one host name or address'
  end

  def test_a_plain_host_server_validates
    cr = build_cr
    cr.hyperv_management_mode = 'scvmm'
    cr.hyperv_scvmm_server = 'vmm.example.com'
    assert cr.valid?
  end

  def test_a_port_outside_the_range_is_refused
    cr = build_cr
    cr.hyperv_management_mode = 'scvmm'
    cr.hyperv_scvmm_port = '70000'

    refute cr.valid?
    assert_includes cr.errors[:hyperv_scvmm_port].join, '70000'
  end

  def test_an_unparseable_port_blames_what_the_operator_typed
    cr = build_cr
    cr.hyperv_management_mode = 'scvmm'
    cr.hyperv_scvmm_port = '8100s'

    assert_equal '8100s', cr.attrs[:hyperv_scvmm_port], 'the repair never happens'
    refute cr.valid?
    assert_includes cr.errors[:hyperv_scvmm_port].join, '8100s'
  end

  def test_a_job_timeout_above_the_ceiling_is_refused_verbatim
    cr = build_cr
    cr.hyperv_management_mode = 'scvmm'
    cr.hyperv_scvmm_job_timeout = '7201'

    refute cr.valid?
    assert_includes cr.errors[:hyperv_scvmm_job_timeout].join, '7201'
  end

  def test_a_non_numeric_job_timeout_is_refused_verbatim
    cr = build_cr
    cr.hyperv_management_mode = 'scvmm'
    cr.hyperv_scvmm_job_timeout = 'half an hour'

    assert_equal 'half an hour', cr.attrs[:hyperv_scvmm_job_timeout], 'the repair never happens'
    refute cr.valid?
    assert_includes cr.errors[:hyperv_scvmm_job_timeout].join, 'half an hour'
  end

  def test_the_floor_rides_the_new_range
    cr = build_cr
    cr.hyperv_management_mode = 'scvmm'
    cr.hyperv_scvmm_job_timeout = '60'

    assert cr.valid?
    assert_equal 60, cr.effective_scvmm_job_timeout
  end

  def test_a_set_timeout_in_the_range_rides_verbatim
    cr = build_cr
    cr.hyperv_management_mode = 'scvmm'
    cr.hyperv_scvmm_job_timeout = '3600'

    assert cr.valid?
    assert_equal 3600, cr.effective_scvmm_job_timeout
  end

  def test_a_job_timeout_below_the_range_is_refused
    %w[30 0 -5].each do |value|
      cr = build_cr
      cr.hyperv_management_mode = 'scvmm'
      cr.hyperv_scvmm_job_timeout = value

      refute cr.valid?, value
      assert_includes cr.errors[:hyperv_scvmm_job_timeout].join, value
    end
  end

  # An older version stored 45. That value must not block a change of another setting.
  def test_a_stored_low_job_timeout_allows_an_unrelated_edit
    cr = build_cr
    cr.hyperv_management_mode = 'scvmm'
    cr.hyperv_scvmm_job_timeout = '45'
    cr.stubs(persisted?: true, attrs_in_database: cr.attrs.dup)
    cr.hyperv_scvmm_port = '8101'

    assert cr.valid?, cr.errors.full_messages.to_sentence
    cr.hyperv_scvmm_job_timeout = '44'
    refute cr.valid?, 'a new low value is refused'
    cr.hyperv_scvmm_job_timeout = '45'
    assert_equal 45, cr.hyperv_scvmm_job_timeout, 'the stored value is never repaired'
    assert_equal ForemanHyperv::ScvmmSettings::SCVMM_JOB_TIMEOUT_DEFAULT, cr.effective_scvmm_job_timeout
  end

  def test_a_blank_job_timeout_reads_as_the_default
    cr = build_cr
    assert_equal ForemanHyperv::ScvmmSettings::SCVMM_JOB_TIMEOUT_DEFAULT, cr.effective_scvmm_job_timeout
  end

  # The job timeout does not depend on the operation timeout, valid or not.
  def test_a_non_numeric_operation_timeout_no_longer_crashes_the_job_timeout_gate
    cr = build_cr
    cr.hyperv_management_mode = 'scvmm'
    cr.hyperv_operation_timeout = 'not-a-number'
    cr.hyperv_scvmm_job_timeout = '120'

    begin
      cr.valid?
    rescue ArgumentError
      flunk 'the operation wait crashed the job timeout gate'
    end
    assert_empty cr.errors[:hyperv_scvmm_job_timeout], 'a valid job timeout is refused by nothing'
    assert_equal 120, cr.effective_scvmm_job_timeout
  end

  def test_a_blank_job_timeout_stands_aside_for_the_default
    cr = build_cr
    cr.hyperv_management_mode = 'scvmm'
    cr.hyperv_scvmm_job_timeout = ''

    assert_nil cr.attrs[:hyperv_scvmm_job_timeout]
    assert cr.valid?
  end

  def test_the_direct_mode_composes_a_byte_identical_option_bag
    cr = build_cr
    options = cr.fog_client_options(CR_URL, primary: true)

    assert_not_includes options.keys, :hyperv_management_mode
    assert_not_includes options.keys, :hyperv_scvmm_server
    assert_not_includes options.keys, :hyperv_scvmm_port
    assert_equal CR_URL, options[:hyperv_endpoint]
  end
end
