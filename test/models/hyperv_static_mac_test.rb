# frozen_string_literal: true

require 'test_helper'
require 'active_support/test_case'

# A brand-new synthetic adapter starts dynamic, and the old create path ran
# the machine once to let the hypervisor populate the MAC before pinning it:
# that restart fires PXE attempts on a Gen2 machine before the build is
# recorded, and pays two shells every create. The path now assigns a static
# MAC from the host's own administered range (Get-VMHost answers the bounds),
# stepping through the range because the listener does NOT refuse a duplicate
# at write time — it accepts the write — so the walk dedupes against this
# machine's own adapters plus the MACs Foreman has already answered for the
# resource. A NIC whose walk is exhausted, or a host whose range cannot be
# read, falls back to the measured populate-by-restart cycle, which stays
# exactly as it was.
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

class HypervStaticMacTest < ActiveSupport::TestCase
  alias assert_not refute

  RANGE_MIN = '00155D1FD200'
  RANGE_MAX = '00155D1FD2FF'

  def setup
    unless FOREMAN_BOOT || (defined?(Rails) && Rails.application)
      skip 'Needs a booted Foreman (rake test:plugins): these cover model-level NIC semantics.'
    end
    begin
      require 'mocha/minitest'
    rescue LoadError
      skip 'mocha is not available outside the Foreman bundle.'
    end
  end

  # One network adapter as the plugin sees it: the two attributes it writes,
  # the save it triggers, and the refusals the harness means to stage.
  class NicDouble
    attr_reader :save_attempts, :dirty
    # The reader rides attr_reader; the writer below is the point of the
    # double (it marks the adapter dirty the way fog's model does).
    attr_reader :mac_address

    def initialize(dynamic:, mac: nil, refuse: [])
      @dynamic = dynamic
      @mac_address = mac
      @initial_dynamic = dynamic
      @initial_mac = mac
      @refuse = refuse
      @save_attempts = []
      @dirty = false
    end

    def dynamic_mac_address_enabled
      @dynamic
    end

    def dynamic_mac_address_enabled=(value)
      @dynamic = value
      @dirty = true
    end

    def mac_address=(value)
      @mac_address = value
      @dirty = true
    end

    # The fog model's persistence verb: save answers true/false and must be
    # called save, not save?, to be the contract the plugin leans on.
    def save
      @save_attempts << @mac_address
      if @refuse == :all || @refuse.include?(@mac_address)
        # The listener refused: the host state never changed, which is what a
        # reload answers afterwards, and nothing is pending anymore.
        @dynamic = @last_saved&.first || @initial_dynamic
        @mac_address = @last_saved&.last || @initial_mac
        @dirty = false
        raise Fog::Errors::Error, 'MAC in use'
      end
      @last_saved = [@dynamic, @mac_address]
      @dirty = false
      true
    end

    def dirty?
      @dirty
    end
  end

  class AdaptersDouble
    attr_reader :nics

    def initialize(*nics)
      @nics = nics
    end

    def all(_opts = {})
      @nics
    end

    def reload
      @nics
    end
  end

  class VmDouble
    attr_reader :calls

    def initialize(*nics)
      @adapters = AdaptersDouble.new(*nics)
      @calls = []
    end

    def network_adapters
      @adapters
    end

    def start
      @calls << :start
    end

    def stop(options = {})
      @calls << [:stop, options]
    end
  end

  def build_cr(nics:, min: RANGE_MIN, max: RANGE_MAX)
    cr = ForemanHyperv::Hyperv.new(name: 'lab-cr', url: 'http://hv.example:5985/wsman', user: 'u', password: 'p')
    host = stub('host', mac_address_minimum: min, mac_address_maximum: max)
    cr.stubs(:hypervisor).returns(host)
    [cr, VmDouble.new(*nics)]
  end

  # Empty interfaces_attributes: the switch/adapter shaping is not what these
  # tests watch — only what the MAC path does once the NICs exist.
  ATTRS = { interfaces_attributes: {} }.freeze

  def mac_value(hex)
    hex.to_i(16)
  end

  def test_dynamic_adapters_take_static_macs_from_the_host_range_without_a_restart
    first = NicDouble.new(dynamic: true)
    second = NicDouble.new(dynamic: true)
    cr, vm = build_cr(nics: [first, second])

    cr.send(:create_interfaces, vm, ATTRS)

    assert_equal [], vm.calls, 'the machine is never run to populate a MAC that was assigned'
    assert_equal 1, first.save_attempts.size
    assert_equal 1, second.save_attempts.size
    [first, second].each do |nic|
      assert_not_predicate nic, :dynamic_mac_address_enabled
      assert_match(/\A\h{12}\z/, nic.mac_address)
      assert_operator mac_value(nic.mac_address), :>=, mac_value(RANGE_MIN)
      assert_operator mac_value(nic.mac_address), :<=, mac_value(RANGE_MAX)
    end
    assert_not_equal first.mac_address, second.mac_address,
                     'two adapters on one machine never receive one MAC'
  end

  def test_the_walk_steps_over_a_mac_the_listener_refuses
    nic = NicDouble.new(dynamic: true, refuse: [RANGE_MIN])
    cr, vm = build_cr(nics: [nic])

    cr.send(:create_interfaces, vm, ATTRS)

    assert_equal 2, nic.save_attempts.size, 'the first candidate was refused and the walk moved on'
    assert_not_equal RANGE_MIN, nic.mac_address
    assert_equal [], vm.calls, 'a refused candidate is not a reason to restart'
  end

  def test_a_mac_the_machine_already_carries_is_not_offered_twice
    first = NicDouble.new(dynamic: false, mac: RANGE_MIN)
    second = NicDouble.new(dynamic: true)
    cr, vm = build_cr(nics: [first, second])

    cr.send(:create_interfaces, vm, ATTRS)

    assert_equal [], first.save_attempts, 'a static adapter is left exactly as it is'
    assert_not_equal RANGE_MIN, second.mac_address
    assert_equal [], vm.calls
  end

  def test_the_macs_foreman_answered_for_other_machines_are_stepped_over
    nic = NicDouble.new(dynamic: true)
    cr, vm = build_cr(nics: [nic])
    cr.stubs(:assigned_macs_on_this_resource).returns([RANGE_MIN])

    cr.send(:create_interfaces, vm, ATTRS)

    assert_equal 1, nic.save_attempts.size
    assert_not_equal RANGE_MIN, nic.mac_address,
                     'a MAC already answered for another machine of this resource is not offered again'
    assert_includes (mac_value(RANGE_MIN)..mac_value(RANGE_MAX)), mac_value(nic.mac_address)
    assert_equal [], vm.calls, 'an inventory collision stepped over is not a reason to restart'
  end

  def test_a_host_without_a_readable_range_falls_back_to_the_measured_cycle
    nic = NicDouble.new(dynamic: true)
    cr, vm = build_cr(nics: [nic], min: '', max: '')

    cr.send(:create_interfaces, vm, ATTRS)

    assert_includes vm.calls, :start
    assert_includes vm.calls, [:stop, { turn_off: true }]
    assert_not_predicate nic, :dynamic_mac_address_enabled
  end

  def test_an_adapter_whose_whole_walk_is_refused_falls_back_to_the_measured_cycle
    refused = Array.new(ForemanHyperv::Hyperv::MAC_ASSIGN_ATTEMPTS) do |k|
      format('%012X', RANGE_MIN.to_i(16) + (k * 16))
    end
    nic = NicDouble.new(dynamic: true, refuse: refused)
    cr, vm = build_cr(nics: [nic])

    cr.send(:create_interfaces, vm, ATTRS)

    assert_equal refused, nic.save_attempts.first(ForemanHyperv::Hyperv::MAC_ASSIGN_ATTEMPTS),
                 'the walk offered every candidate it planned and the listener refused them all'
    assert_includes vm.calls, :start, 'the exhausted walk hands the NIC to the populate-by-restart path'
    assert_includes vm.calls, [:stop, { turn_off: true }]
    assert_not_predicate nic, :dynamic_mac_address_enabled, 'the fallback cycle still pins the adapter'
  end

  def test_all_static_adapters_mean_no_assignment_and_no_restart_at_all
    nic = NicDouble.new(dynamic: false, mac: RANGE_MIN)
    cr, vm = build_cr(nics: [nic])

    cr.send(:create_interfaces, vm, ATTRS)

    assert_equal [], nic.save_attempts
    assert_equal [], vm.calls
  end

  # The writer an operator-spoken MAC rides: the create writes and the edit
  # path's mac ||= both land here, and fog puts a MAC on the wire only when
  # the dynamic flag is off — so the flag rides the write, and an all-zero
  # MAC ("unset") never flips it. The walk above assigns mac_address=
  # directly and is unaffected.
  def test_a_named_mac_assigns_the_address_and_clears_the_dynamic_flag
    nic = Fog::Hyperv::Compute::NetworkAdapter.new

    nic.mac = 'aa:bb:cc:dd:ee:ff'

    assert_equal 'AABBCCDDEEFF', nic.mac_address
    assert_equal false, nic.dynamic_mac_address_enabled
    assert_equal 'aa:bb:cc:dd:ee:ff', nic.mac
  end

  def test_a_blank_mac_falls_back_without_touching_the_flag
    nic = Fog::Hyperv::Compute::NetworkAdapter.new

    nic.mac = ''

    assert_equal Fog::Hyperv::Compute::NetworkAdapter::NIC_FALLBACK_MAC, nic.mac_address
    assert_equal true, nic.dynamic_mac_address_enabled
    assert_nil nic.mac
  end

  def test_an_all_zero_mac_is_unset_and_keeps_the_dynamic_flag
    nic = Fog::Hyperv::Compute::NetworkAdapter.new

    nic.mac = '00:00:00:00:00:00'

    assert_equal Fog::Hyperv::Compute::NetworkAdapter::NIC_FALLBACK_MAC, nic.mac_address
    assert_equal true, nic.dynamic_mac_address_enabled
  end

  def test_a_call_site_or_assign_keeps_a_mac_the_adapter_already_carries
    nic = Fog::Hyperv::Compute::NetworkAdapter.new
    nic.mac = 'aa:bb:cc:dd:ee:ff'

    nic.mac ||= '11:22:33:44:55:66'

    assert_equal 'AABBCCDDEEFF', nic.mac_address
  end
end
