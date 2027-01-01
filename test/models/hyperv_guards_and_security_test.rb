# frozen_string_literal: true

require 'test_helper'

# Regression and security tests for interface sync, cache recovery, cluster fan-out memoization,
# input validation, boot disk http rules, key passphrase rescue, and cross-mode parity.
class HypervGuardsAndSecurityTest < ActiveSupport::TestCase
  VM_GUID = '94f8b7b0-2a1d-4a1d-9f2e-6c0f1d2e3a4b'

  def build_cr(mode: 'direct')
    ForemanHyperv::Hyperv.new(
      name: 'hv-test',
      url: 'https://hv01.example.com:5986/wsman',
      user: 'hvadmin',
      password: 'secret',
      hyperv_management_mode: mode
    )
  end

  def test_hyperv_key_pass_is_filtered_from_rails_logs
    assert_includes Rails.application.config.filter_parameters, :hyperv_key_pass
  end

  def test_direct_connection_error_sanitizes_newlines_and_control_characters
    cr = build_cr(mode: 'direct')
    cr.stubs(:hypervisor_attributes).raises(StandardError, "winrm\u0001 timeout\nsecret details")

    message = cr.direct_connection_error

    assert_equal 'winrm timeout', message
    refute_match(/[\r\n]/, message)
  end

  def test_input_validation_refuses_anything_but_rows_of_settings
    [
      { interfaces_attributes: { '0' => ['evil'] } },
      { interfaces_attributes: { '0' => 'oops' } },
      { volumes_attributes: { '0' => 42 } },
      { interfaces_attributes: ['evil'] },
      { interfaces_attributes: 'oops' },
      { interfaces_attributes: { '0' => { compute_attributes: 'oops' } } }
    ].each do |payload|
      assert_raises(ForemanHyperv::UnsafeIdentifier, "expected refusal for #{payload.inspect}") do
        ForemanHyperv::InputValidation.validate_hash!(payload, context: :vm)
      end
    end

    assert_nothing_raised { ForemanHyperv::InputValidation.validate_hash!({ volumes_attributes: '' }, context: :vm) }
  end

  def test_hyperv_sync_interfaces_tolerates_nil_compute_attributes
    host = Host::Managed.new(name: 'web1.example.com')
    nic_with_nil = stub('nic', physical?: true, marked_for_destruction?: false, compute_attributes: nil,
                               mac: '00:15:5d:01:02:03', identifier: 'eth0', ip: nil, name: nil, type: 'Nic::Managed')
    nic_with_nil.expects(:save!).once
    fog_nic = stub('fog_nic', id: 'nic-1', mac: '00:15:5d:01:02:03')
    vm = stub('vm', interfaces: [fog_nic])
    vm.stubs(:select_nic).returns(fog_nic)

    host.stubs(:interfaces).returns([nic_with_nil])
    host.stubs(:compute_object).returns(vm)
    host.stubs(:vm=).returns(vm)
    host.stubs(:vm).returns(vm)

    assert_nothing_raised { host.send(:hyperv_sync_interfaces) }
  end

  def test_scvmm_fabric_recovers_after_negative_error_ttl
    cr = build_cr(mode: 'scvmm')
    calls = 0
    cr.define_singleton_method(:scvmm_fabric_read) do |fresh:|
      calls += 1
      raise StandardError, 'transient blip' if calls == 1

      { hosts: [{ id: 'h1', name: 'node1' }], _fresh: fresh }
    end

    assert_raises(StandardError) { cr.scvmm_fabric }
    assert_raises(StandardError) { cr.scvmm_fabric }
    assert_equal 1, calls, 'within TTL the failure stays memoized'

    travel(35.seconds) do
      fabric = cr.scvmm_fabric
      assert_equal 'node1', fabric[:hosts].first[:name]
      assert_equal 2, calls
    end
  end

  def test_connection_error_fresh_failure_clears_hypervisor_cache
    cr = build_cr(mode: 'direct')
    cache_double = stub('cache', cache_enabled?: true)
    cache_double.expects(:delete).with(cr.send(:hypervisor_cache_key)).once
    cr.stubs(:cache).returns(cache_double)
    cr.stubs(:live_hypervisor_attributes).raises(StandardError, 'winrm timeout')

    msg = cr.connection_error(fresh: true)
    assert_includes msg, 'winrm timeout'
  end

  def test_cluster_node_servers_memoizes_all_so_double_walk_fans_out_once
    cr = build_cr(mode: 'direct')
    vm = stub('vm', id: VM_GUID)
    reads = 0
    servers = Object.new
    servers.define_singleton_method(:all) do |_filters = {}|
      reads += 1
      [vm]
    end
    cr.stubs(:client).returns(stub('client', servers: servers))
    collection = ForemanHyperv::ClusterNodeServers.new(cr)
    ForemanHyperv::ClusterMachineListing.any_instance.stubs(:node_names).returns(nil)

    first = collection.all
    second = collection.to_a

    assert_equal [vm], first
    assert_equal [vm], second
    assert_equal 1, reads
  end

  def test_bootdisk_transfer_enforces_https_unless_http_is_explicitly_allowed
    url = 'http://foreman.example.com'
    Setting.stubs(:[]).returns('')
    Setting.stubs(:[]).with(:unattended_url).returns(url)
    Setting.stubs(:[]).with(:hyperv_bootdisk_allow_http_pull).returns(true)
    Rails.logger.expects(:warn).with(regexp_matches(/not encrypted/)).once
    assert_equal "#{url}/bootdisk-pull", ForemanHyperv::BootdiskTransfer.send(:transfer_url!)

    Setting.stubs(:[]).with(:hyperv_bootdisk_pull_ca_thumbprint).returns('a' * 64)
    pinned = assert_raises(ForemanHyperv::OperationRefused) { ForemanHyperv::BootdiskTransfer.send(:transfer_url!) }
    assert_includes pinned.message, 'https'

    Setting.stubs(:[]).with(:hyperv_bootdisk_pull_ca_thumbprint).returns('')
    Setting.stubs(:[]).with(:hyperv_bootdisk_allow_http_pull).returns(false)
    forbidden = assert_raises(ForemanHyperv::OperationRefused) { ForemanHyperv::BootdiskTransfer.send(:transfer_url!) }
    assert_includes forbidden.message, 'hyperv_bootdisk_allow_http_pull'
  end

  def test_bootdisk_transfer_refuses_http_for_non_boolean_allow_settings
    url = 'http://foreman.example.com'
    Setting.stubs(:[]).returns('')
    Setting.stubs(:[]).with(:unattended_url).returns(url)
    Setting.stubs(:[]).with(:hyperv_bootdisk_pull_ca_thumbprint).returns('')

    [nil, 'false'].each do |value|
      Setting.stubs(:[]).with(:hyperv_bootdisk_allow_http_pull).returns(value)
      assert_raises(ForemanHyperv::OperationRefused) do
        ForemanHyperv::BootdiskTransfer.send(:transfer_url!)
      end
    end
  end

  def test_a_passphrase_that_cannot_be_decrypted_answers_none
    cr = build_cr(mode: 'direct')
    cr.attrs[:hyperv_key_pass] = 'encrypted-corrupt-value'
    cr.stubs(:decrypt_field).raises(OpenSSL::Cipher::CipherError, 'bad decrypt')
    assert_nil cr.hyperv_key_pass

    # With a wrong key Foreman answers the encrypted text itself.
    cr.stubs(:decrypt_field).returns('encrypted-corrupt-value')
    assert_nil cr.hyperv_key_pass
  end

  def test_cross_mode_input_validation_parity_refuses_unsafe_ids_before_wire
    %w[direct scvmm].each do |mode|
      cr = build_cr(mode: mode)
      assert_raises(ForemanHyperv::UnsafeIdentifier, "mode #{mode} must refuse non-GUID uuid") do
        cr.find_vm_by_uuid("'; Remove-VM * -Force; '")
      end
    end
  end
end
