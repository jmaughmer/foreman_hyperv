# frozen_string_literal: true

require 'test_helper'
require 'active_support/test_case'

# The two refusal classes live under app/ and autoload inside a booted Foreman
# app; the pure validator tests supply stand-ins when the app is not booted,
# so the module's decisions are pinned either way.
unless ForemanHyperv.const_defined?(:UnsafeIdentifier)
  ForemanHyperv.const_set(:UnsafeIdentifier, Class.new(StandardError))
  ForemanHyperv.const_set(:OperationRefused, Class.new(StandardError))
end

class InputValidationTest < ActiveSupport::TestCase
  # Foreman's own test helper ships assert_not; bare ActiveSupport stops at
  # assert_not_equal and the plugin's minimal helper ships neither, so this
  # one alias is owned here and the file runs in every one of those worlds.
  alias assert_not refute
  IV = ForemanHyperv::InputValidation

  # v4 GUID — the shape fog's own constant demands.
  GUID = '6cc7ff7b-2d34-4b52-8f97-5f0fef77e04e'

  # The strings a character allowlist used to refuse: quote, double-quote,
  # subexpression, semicolon, backtick, newline, and the provider wildcards.
  # Quoting moved to the fog wire boundary, so honest fields now CARRY them.
  QUOTY = [
    "x';whoami;'",
    'evil"quote',
    'x$(whoami)',
    'x;y',
    'x`y`',
    "x\n';whoami;'",
    'x[1]',
    'x]y',
    'x*y',
    'x?'
  ].freeze

  def test_guid_predicate_is_fogs_own_anchored_test
    assert IV.guid?(GUID)
    assert_not IV.guid?('some-vm-name')
    assert_not IV.guid?('')
    assert_not IV.guid?("#{GUID}\n';whoami;'")
    # A ^…$ anchor would let the newline case through; \A..\z does not.
    assert_raises(ForemanHyperv::UnsafeIdentifier) { IV.validate_id!("#{GUID}\n';whoami;'") }
    IV.validate_id!(GUID)
  end

  def test_ids_everywhere_must_be_guids
    assert_raises(ForemanHyperv::UnsafeIdentifier) { IV.validate_id!("a'b") }
    assert_raises(ForemanHyperv::UnsafeIdentifier) { IV.validate_id!('plain-name') }
    IV.validate_id!(GUID)

    assert_raises(ForemanHyperv::UnsafeIdentifier) { IV.validate_hash!({ vm_id: "a'b" }) }
    assert_raises(ForemanHyperv::UnsafeIdentifier) { IV.validate_hash!({ identity: 'name-not-id' }) }
    IV.validate_hash!({ vm_id: GUID, identity: GUID })

    # The nested device ids the forms round-trip stay legal when they are real.
    IV.validate_hash!({ volumes_attributes: { '0' => { id: GUID, _delete: '1' } } })
    assert_raises(ForemanHyperv::UnsafeIdentifier) do
      IV.validate_hash!({ volumes_attributes: { '0' => { id: "a'b" } } })
    end
  end

  # The contract the character allowlist never had: text that a field can
  # honestly carry reaches fog — quoted there — rather than dying here. A
  # switch name with parentheses, a notes blob with every shell metacharacter,
  # a UNC shelf path, and an apostrophe in a machine name are all form traffic
  # the wire quotes, not injections.
  def test_quoting_belongs_to_the_wire_not_to_this_gate
    QUOTY.each do |value|
      IV.validate_hash!({ name: value }, context: :vm)
      IV.validate_hash!({ notes: value }, context: :vm)
      IV.validate_hash!({ computer_name: value }, context: :vm)
      IV.validate_hash!({ cluster_name: value }, context: :vm)
      IV.validate_hash!({ iso_upload_storage: value }, context: :vm)
      IV.validate_hash!({ name: value, switch_name: value, mac: value }, context: :nic)
      IV.validate_hash!({ basename: value, path: value, datastore: value }, context: :hdd)
    end
    IV.validate_hash!({ ip: "1.2.3.4';whoami;'" }, context: :nic)
    IV.validate_hash!({ ip6: 'fe80::$(id)' }, context: :nic)
  end

  def test_machine_hash_never_carries_path_or_service
    assert_raises(ForemanHyperv::UnsafeIdentifier) { IV.validate_hash!({ path: 'C:\\ClusterStorage\\Volume1' }) }
    assert_raises(ForemanHyperv::UnsafeIdentifier) { IV.validate_hash!({ service: 'anything' }) }
    # Blank copies are what the existing code deletes before use; they are not a
    # value fog would ever interpolate.
    IV.validate_hash!({ path: '', service: nil })
  end

  def test_nested_device_hashes_refuse_keys_outside_the_fixed_lists
    # send() reaches every setter that exists, so the key list is the fixpoint:
    # computer_name is never a device field, however innocent its value.
    assert_raises(ForemanHyperv::UnsafeIdentifier) do
      IV.validate_hash!({ interfaces_attributes: { '0' => { computer_name: 'host01.example.com' } } })
    end
    assert_raises(ForemanHyperv::UnsafeIdentifier) do
      IV.validate_hash!({ interfaces_attributes: { '0' => { 'x;whoami' => 'y' } } })
    end
    assert_raises(ForemanHyperv::UnsafeIdentifier) do
      IV.validate_hash!({ volumes_attributes: { '0' => { computer_name: 'host01.example.com' } } })
    end
    assert_raises(ForemanHyperv::UnsafeIdentifier) do
      IV.validate_hash!({ volumes_attributes: { '0' => { iso_upload_storage: 'C:\\CS\\V1' } } })
    end
  end

  # The Web UI's nested-attributes JS keys new rows "new_<timestamp>" (or
  # "new_<template>") — a child block wearing one is still the child block,
  # and a volume row may carry _destroy like any other indexed row.
  def test_ui_generated_row_keys_and_volume_destroy_pass
    IV.validate_hash!(
      volumes_attributes: {
        '0' => { basename: 'Disk 1', size_bytes: 134_217_728 },
        'new_1733420000123' => { basename: 'data', size_bytes: 1_073_741_824 }
      },
      interfaces_attributes: { 'new_1733420000456' => { switch_name: 'vSwitch' } }
    )
    IV.validate_hash!(volumes_attributes: { '0' => { id: GUID, _destroy: '1' } })

    # The widening stops at the row key: unknown keys INSIDE a new_ row are
    # still refused, and a garbage row key is still not a collection.
    assert_raises(ForemanHyperv::UnsafeIdentifier) do
      IV.validate_hash!(volumes_attributes: { 'new_1733420000123' => { computer_name: 'host01.example.com' } })
    end
    assert_raises(ForemanHyperv::UnsafeIdentifier) do
      IV.validate_hash!(volumes_attributes: { '0 && rm' => { basename: 'd' } })
    end
  end

  # A nested hash no model of ours describes is fog's constructor's business:
  # it refuses what it has no attribute for, one layer below this gate.
  def test_unknown_nested_blocks_pass_to_the_fog_constructor
    IV.validate_hash!({ some_block: { 'odd key;' => 'x', fine_key: 'plain value' } })
  end

  def test_legitimate_hashes_pass
    IV.validate_hash!(
      name: 'vm01.example.com',
      notes: 'Built by CI: ok (lab) #42 count=7 & more',
      computer_name: 'host01.example.com',
      cluster_name: 'CLUSTER01',
      generation: 2,
      processor_count: 2,
      memory_startup: 1_073_741_824,
      dynamic_memory_enabled: '1',
      secure_boot_enabled: false,
      boot_device: 'NetworkAdapter',
      foreman_firmware: 'uefi_secure_boot',
      start: true,
      interfaces_attributes: {
        '0' => {
          mac: '00:15:5D:01:02:03',
          switch_name: 'WSL (Hyper-V firewall)',
          compute_attributes: {
            id: GUID,
            switch_id: GUID,
            vlan_operation_mode: 'Trunk',
            native_vlan_id: '10',
            allowed_vlan_ids: '1-5,7'
          }
        }
      },
      volumes_attributes: {
        '0' => { basename: 'Disk 1', size_bytes: 134_217_728, datastore: 'C:\\ClusterStorage\\Volume1' },
        '1' => { id: GUID, size_bytes: 268_435_456 }
      }
    )

    # The API/hammer list shapes meet the same model lists.
    IV.validate_hash!(interfaces_attributes: [{ name: 'Network Adapter', mac_address: '00155D0A0B0C' }])
    IV.validate_hash!(volumes_attributes: [{ basename: 'Disk', size: 1024 }])
    IV.validate_hash!({ mac: '00155D0A0B0C' }, context: :nic)
  end

  # Core's ComputeResource#host_interfaces_attrs merges ip: and ip6: onto
  # every physical NIC's compute_attributes — so a UI create carries them even
  # though they name nothing Hyper-V is asked to do (the compound's adapter-row
  # vocabulary excludes them before any wire). They are legitimate form traffic.
  def test_nic_context_accepts_cores_passthrough_ip_keys
    IV.validate_hash!(
      interfaces_attributes: {
        '0' => {
          _destroy: '0',
          identity: '',
          switch_id: '',
          vlan_operation_mode: 'Untagged',
          ip: '192.0.2.5/24',
          ip6: ''
        }
      }
    )
    IV.validate_hash!({ ip: '198.51.100.7' }, context: :nic)
    IV.validate_hash!({ ip6: '2001:db8::1' }, context: :nic)
  end

  # The edit form round-trips identifiers the MACHINE is not addressed by — a
  # NIC identity and a disk id are WMI device paths exactly as the host's WMI
  # layer reports them (the NIC's is the two-segment adapter path, the disk's
  # carries controller, target, and drive letter). A bare-GUID rule applied to
  # these keys broke the first host-edit POST; the machine is still addressed
  # by the bare GUID demanded up front, and an unmatched device id simply
  # matches nothing on the machine.
  def test_edit_roundtrip_device_ids_pass
    wmi_nic = 'Microsoft:1C51C4EE-DF90-4CEE-A9F7-218888711248\\D07B9966-E6F1-4C58-9F4B-C420EBE2A804'
    wmi_disk = 'Microsoft:1C51C4EE-DF90-4CEE-A9F7-218888711248\\D0D76B44-1269-4F42-8150-8D9261FFD283\\0\\0\\D'
    wmi_dvd = 'Microsoft:1C51C4EE-DF90-4CEE-A9F7-218888711248\\D07B9966-E6F1-4C58-9F4B-C420EBE2A804\\0\\1\\E'
    IV.validate_hash!(
      interfaces_attributes: {
        '0' => {
          _destroy: '0', id: '6', identifier: '', name: 'nic-a',
          domain_id: '1', subnet_id: '1', ip: '', ip6: '',
          managed: '1', primary: '1', provision: '1', execution: '1',
          tag: '', attached_to: '',
          compute_attributes: { identity: wmi_nic, switch_id: GUID, vlan_operation_mode: 'Untagged' }
        }
      },
      volumes_attributes: {
        '0' => { id: wmi_disk, basename: 'Disk', size_bytes: '1073741824' },
        '1' => { id: wmi_dvd }
      }
    )
    # The bare shapes that already passed keep passing.
    IV.validate_hash!({ id: GUID }, context: :nic)
    IV.validate_hash!({ identity: GUID }, context: :nic)
    IV.validate_hash!({ id: '6' }, context: :nic)
  end

  def test_machine_addressing_keys_stay_bare_guid
    # switch_id and vm_id name machines and switches on the wire — fog takes
    # its by-id branch on exactly the GUID shape, so a device path or a row id
    # there is a bug, not round-trip traffic.
    assert_raises(ForemanHyperv::UnsafeIdentifier) do
      IV.validate_hash!({ vm_id: 'Microsoft:1C51C4EE-DF90-4CEE-A9F7-218888711248' })
    end
    assert_raises(ForemanHyperv::UnsafeIdentifier) { IV.validate_hash!({ vm_id: '6' }) }
    assert_raises(ForemanHyperv::UnsafeIdentifier) { IV.validate_hash!({ switch_id: '6' }) }
    assert_raises(ForemanHyperv::UnsafeIdentifier) { IV.validate_hash!({ switch_id: 'host01' }) }
  end

  def test_device_id_keys_still_refuse_script_text_and_forged_paths
    bad = [
      "6';whoami;'", 'x$(whoami)', '6;id', 'C:\\ClusterStorage\\Volume1',
      "Microsoft:#{GUID}';whoami;'", "Microsoft:#{GUID}\\..\\..\\windows",
      'Microsoft:1C51C4EE-DF90-4CEE-A9F7-218888711248\\../../x', 'Microsoft:',
      "Microsoft:#{GUID}\\host01", 'host01', 'x[1]'
    ]
    bad.each do |value|
      assert_raises(ForemanHyperv::UnsafeIdentifier, "id accepted #{value.inspect}") do
        IV.validate_hash!({ id: value })
      end
      assert_raises(ForemanHyperv::UnsafeIdentifier, "identity accepted #{value.inspect}") do
        IV.validate_hash!({ identity: value })
      end
    end
  end

  # The SCVMM fabric references join the GUID-shaped keys: fog resolves them
  # name-or-GUID, but the plugin's gate is stricter — the form answers ids
  # from the fabric API, and a name-shaped reference here is a bug, not
  # round-trip traffic.
  def test_scvmm_fabric_references_stay_bare_guid
    assert_raises(ForemanHyperv::UnsafeIdentifier) { IV.validate_hash!({ cloud_id: 'cloud-1' }) }
    assert_raises(ForemanHyperv::UnsafeIdentifier) { IV.validate_hash!({ host_group_id: 'grp' }) }
    IV.validate_hash!({ cloud_id: GUID, host_group_id: '8b9c0d1e-2f3a-4b4c-5d6e-7f8091a2b3c4' })

    nested = { interfaces_attributes: { '0' => { vm_network_id: 'net-1' } } }
    assert_raises(ForemanHyperv::UnsafeIdentifier) { IV.validate_hash!(nested) }
    IV.validate_hash!({ interfaces_attributes: { '0' => { vm_network_id: GUID } } })

    # The create-time references ride the same GUID-only contract.
    %i[vm_template_id hardware_profile_id storage_classification_id guest_os_profile_id].each do |key|
      assert_raises(ForemanHyperv::UnsafeIdentifier, "#{key} accepted a name") do
        IV.validate_hash!({ key => 'template-1' })
      end
      IV.validate_hash!({ key => GUID })
    end
  end

  def test_scvmm_nic_and_disk_keys_pass_the_gate
    nic = {
      vm_network_id: GUID, vm_network_name: 'net-1',
      vm_subnet_id: '2b3c4d5e-6f7a-4b8c-9d0e-1f2a3b4c5d6e',
      logical_switch_id: '3c4d5e6f-7a8b-4c9d-0e1f-2a3b4c5d6e7f',
      port_classification_id: '4d5e6f7a-8b9c-4d0e-1f2a-3b4c5d6e7f80',
      mac_address_type: 'Static', mac_address_pool_id: '5e6f7a8b-9c0d-4e1f-2a3b-4c5d6e7f8091',
      registered_mac: '00-16-D3-CC-00-1B',
      ipv4_address_type: 'Static', ipv4_address_pool_id: '6f7a8b9c-0d1e-4f2a-3b4c-5d6e7f8091a2',
      ipv4_addresses: ['192.0.2.10'],
      ipv6_address_type: 'DHCP', ipv6_address_pool_id: '7a8b9c0d-1e2f-4a3b-4c5d-6e7f8091a2b3',
      vlan_enabled: true, vlan_id: 100
    }
    IV.validate_hash!({ interfaces_attributes: { '0' => nic } })

    disk = { bus: 0, lun: 1, storage_classification_id: '1e2f3a4b-5c6d-4e7f-8091-a2b3c4d5e6f7',
             path: 'C:\\ClusterStorage\\Volume1\\disk' }
    IV.validate_hash!({ volumes_attributes: { '0' => disk } })

    # The fixed lists stay fixed: an unrecognised SCVMM-shaped key still refuses.
    assert_raises(ForemanHyperv::UnsafeIdentifier) do
      IV.validate_hash!({ interfaces_attributes: { '0' => { scvmm_bogus: 'x' } } })
    end
    assert_raises(ForemanHyperv::UnsafeIdentifier) do
      IV.validate_hash!({ volumes_attributes: { '0' => { shared_inches: 1 } } })
    end
  end
end
