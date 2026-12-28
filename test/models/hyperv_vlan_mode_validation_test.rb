# frozen_string_literal: true

require 'test_helper'

# The VLAN-mode gate reads every interface the create carries — including the
# ones the raw API builds from nothing but the hostgroup's subnet.
#
# The VM form always names a mode (the partial renders a select over
# VLAN_OPERATION_MODE), so the gate's else branch never saw a real form. The
# first bare POST /api/v2/hosts against the restored standalone (the
# api_smoke mutating leg) proved the else branch wrong: an API NIC that
# never spoke VLAN arrives with EMPTY compute attributes, and "did not say"
# is not "said something unknown" — the create died with ERF42-1059
# "Interface has unknown VLAN mode" before fog was ever asked. A NIC with no
# VLAN voice carries no VLAN intent: blank answers the same as an explicit
# Untagged. A NON-blank unknown value is still a contradiction someone typed,
# and stays loud.
class HypervVlanModeValidationTest < ActiveSupport::TestCase
  def build_cr
    ForemanHyperv::Hyperv.new(name: 'vlan-gate')
  end

  def attrs_for(compute)
    { interfaces_attributes: { '0' => { compute_attributes: compute } } }
  end

  def test_blank_mode_passes_like_untagged
    cr = build_cr
    cr.send(:validate_interfaces, attrs_for({}))
    cr.send(:validate_interfaces, attrs_for(vlan_operation_mode: ''))
    cr.send(:validate_interfaces, attrs_for(vlan_operation_mode: nil))
    cr.send(:validate_interfaces, attrs_for(vlan_operation_mode: 'Untagged'))
  end

  def test_the_api_shape_that_actually_rides_the_wire_passes
    # The exact NIC hash core's nested attributes produce for a host built
    # from hostgroup + subnet: switch/vlan keys absent entirely.
    cr = build_cr
    cr.send(:validate_interfaces,
            interfaces_attributes: { '0' => { mac: '00:15:5D:0A:0B:0C', attributes: { ip: '192.0.2.10' } } })
  end

  def test_named_modes_keep_their_demands
    cr = build_cr
    assert_raises(Foreman::Exception) do
      cr.send(:validate_interfaces, attrs_for(vlan_operation_mode: 'Access'))
    end
    cr.send(:validate_interfaces, attrs_for(vlan_operation_mode: 'Access', access_vlan_id: '10'))
  end

  def test_unknown_non_blank_modes_stay_loud
    cr = build_cr
    error = assert_raises(Foreman::Exception) do
      cr.send(:validate_interfaces, attrs_for(vlan_operation_mode: 'Tagged'))
    end
    assert_includes error.message, 'unknown VLAN mode'
  end

  # Hyper-V refuses such an id itself, but only after earlier adapters of the edit are saved.
  def test_every_single_vlan_id_must_be_a_whole_number_in_the_vlan_range
    { access_vlan_id: { vlan_operation_mode: 'Access' },
      native_vlan_id: { vlan_operation_mode: 'Trunk', allowed_vlan_ids: '10' },
      primary_vlan_id: { vlan_operation_mode: 'Private', vlan_private_mode: 'Isolated', secondary_vlan_id: 20 },
      secondary_vlan_id: { vlan_operation_mode: 'Private', vlan_private_mode: 'Isolated', primary_vlan_id: 10 } }
      .each do |key, row|
      cr = build_cr
      ['4095', 4095, '10.5', 10.5, 'abc', '-1'].each do |id|
        error = assert_raises(Foreman::Exception, "#{key} #{id}") do
          cr.send(:validate_interfaces, attrs_for(row.merge(key => id)))
        end
        assert_includes error.message, '1 to 4094'
      end
      [nil, '', '0', 0].each do |id|
        error = assert_raises(Foreman::Exception) { cr.send(:validate_interfaces, attrs_for(row.merge(key => id))) }
        assert_includes error.message, 'missing'
      end
      ['1', 4094, '4094'].each { |id| cr.send(:validate_interfaces, attrs_for(row.merge(key => id))) }
    end
  end

  def test_a_vlan_list_needs_at_least_one_id
    { allowed_vlan_ids: { vlan_operation_mode: 'Trunk', native_vlan_id: '1' },
      secondary_vlan_ids: { vlan_operation_mode: 'Private', vlan_private_mode: 'Promiscuous', primary_vlan_id: '1' } }
      .each do |key, row|
      [nil, '', ' , ', []].each do |list|
        error = assert_raises(Foreman::Exception, list.inspect) do
          build_cr.send(:validate_interfaces, attrs_for(row.merge(key => list)))
        end
        assert_includes error.message, 'missing'
      end
      build_cr.send(:validate_interfaces, attrs_for(row.merge(key => '10,20-22')))
    end
  end
end
