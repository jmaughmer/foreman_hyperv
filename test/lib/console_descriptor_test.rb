# frozen_string_literal: true

require 'test_helper'
require 'active_support/test_case'

class ConsoleDescriptorTest < ActiveSupport::TestCase
  VM_ID = '123e4567-e89b-12d3-a456-426614174000'
  HOST = 'hv.example'

  def test_rdp_has_exact_content_and_crlf_endings_with_default_port
    descriptor = build_descriptor

    assert_equal expected_rdp(host: HOST, port: 2179), descriptor.rdp
    assert descriptor.rdp.end_with?("\r\n")
    refute_match(/(?<!\r)\n/, descriptor.rdp)
  end

  def test_rdp_uses_a_custom_port
    descriptor = build_descriptor(port: 2180)

    assert_equal expected_rdp(host: HOST, port: 2180), descriptor.rdp
  end

  def test_uppercase_guid_is_normalized_in_vm_id_and_pcb
    descriptor = build_descriptor(vm_id: VM_ID.upcase)

    assert_equal VM_ID, descriptor.vm_id
    assert_includes descriptor.rdp, "pcb:s:#{VM_ID}\r\n"
    refute_includes descriptor.rdp, VM_ID.upcase
  end

  def test_bracketed_and_unbracketed_ipv6_hosts_are_canonicalized
    ['[2001:db8::10]', '2001:db8::10'].each do |host|
      descriptor = build_descriptor(host: host)

      assert_equal '[2001:db8::10]', descriptor.host
      assert_includes descriptor.rdp, "full address:s:[2001:db8::10]\r\n"
    end
  end

  def test_freerdp_target_omits_the_default_port
    assert_equal HOST, ForemanHyperv::ConsoleDescriptor.freerdp_target(HOST)
    assert_equal '[2001:db8::10]',
                 ForemanHyperv::ConsoleDescriptor.freerdp_target('[2001:db8::10]')
  end

  def test_freerdp_target_appends_a_custom_port
    assert_equal 'hv.example:2180',
                 ForemanHyperv::ConsoleDescriptor.freerdp_target(HOST, 2180)
    assert_equal '[2001:db8::10]:2180',
                 ForemanHyperv::ConsoleDescriptor.freerdp_target('[2001:db8::10]', 2180)
  end

  def test_freerdp_command_formats_target_vm_and_certificate_policy
    command = ForemanHyperv::ConsoleDescriptor.freerdp_command(
      host: '[2001:db8::10]', vm_id: VM_ID, port: 2180
    )

    assert_equal "xfreerdp3 /v:[2001:db8::10]:2180 /vmconnect:#{VM_ID} /cert:tofu", command
  end

  def test_rdp_filename_sanitizes_names
    expectations = {
      'web1' => 'web1.rdp',
      'web 1 / primary' => 'web_1_primary.rdp',
      '日本語' => "#{VM_ID}.rdp",
      '../../../etc/passwd' => '_.._.._etc_passwd.rdp',
      '...' => "#{VM_ID}.rdp",
      "web1\r\nfoo" => 'web1_foo.rdp',
      '' => "#{VM_ID}.rdp"
    }

    expectations.each do |name, filename|
      assert_equal filename, build_descriptor(name: name).rdp_filename, "name: #{name.inspect}"
    end
  end

  def test_vm_name_is_not_rendered_and_to_h_has_no_credentials_or_urls
    descriptor = build_descriptor(name: 'private-vm-name')

    refute_includes descriptor.rdp, 'private-vm-name'
    assert_equal %i[type name vm_id host port rdp_filename rdp], descriptor.to_h.keys
  end

  def test_invalid_vm_id_raises_unsafe_identifier
    assert_raises(ForemanHyperv::UnsafeIdentifier) { build_descriptor(vm_id: '../unsafe') }
  end

  def test_invalid_hosts_raise_argument_error
    ['', 'http://hv.example', "hv.example\nother", 'hv example'].each do |host|
      assert_raises(ArgumentError, "host: #{host.inspect}") { build_descriptor(host: host) }
    end
  end

  def test_invalid_ports_raise_argument_error
    [0, 65_536, 'abc', nil].each do |port|
      assert_raises(ArgumentError, "port: #{port.inspect}") { build_descriptor(port: port) }
    end
  end

  private

  def build_descriptor(name: 'web1', vm_id: VM_ID, host: HOST, port: 2179)
    ForemanHyperv::ConsoleDescriptor.new(name: name, vm_id: vm_id, host: host, port: port)
  end

  def expected_rdp(host:, port:)
    lines = [
      "full address:s:#{host}",
      "server port:i:#{port}",
      "pcb:s:#{VM_ID}",
      'negotiate security layer:i:0',
      'enablecredsspsupport:i:1',
      'authentication level:i:2',
      'prompt for credentials:i:1',
      'autoreconnection enabled:i:0',
      'redirectclipboard:i:0',
      'redirectprinters:i:0',
      'redirectsmartcards:i:0',
      'redirectcomports:i:0',
      'redirectwebauthn:i:0',
      'drivestoredirect:s:'
    ]
    "#{lines.join("\r\n")}\r\n"
  end
end
