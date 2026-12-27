# frozen_string_literal: true

require 'test_helper'
require 'active_support/test_case'
require 'zlib'

# A brand-new synthetic adapter starts dynamic, and the old create path ran
# the machine once to let the hypervisor populate the MAC before pinning it:
# that restart fires PXE attempts on a Gen2 machine before the build is
# recorded, and pays two shells every create. The path now assigns a static
# MAC from the host's own administered range (Get-VMHost answers the bounds),
# stepping through the range because the listener does NOT refuse a duplicate
# at write time — it accepts the write — so the walk dedupes against this
# machine's own adapters plus the MACs Foreman has already answered for the
# resource. The compound create pre-assigns the MACs ahead of the one script
# and runs this walk only for the rows it could not place; a NIC whose walk
# is exhausted, or a host whose range cannot be read, falls back to the
# documented populate-by-restart cycle, which stays exactly as it was.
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
    attr_reader :nics, :all_calls

    def initialize(*nics)
      @nics = nics
      @all_calls = 0
    end

    def all(_opts = {})
      @all_calls += 1
      @nics
    end

    delegate :first, to: :@nics

    def reload
      @nics
    end
  end

  # The machine's own fog client, answering the host-wide adapter read the
  # MAC walk dedupes against — one scripted answer per node, counted per call.
  class ServiceDouble
    attr_reader :adapter_reads

    def initialize(host_macs: [])
      @host_macs = host_macs
      @adapter_reads = 0
    end

    def get_vm_network_adapter(**_options)
      @adapter_reads += 1
      @host_macs.map { |mac| { mac_address: mac } }
    end
  end

  class VmDouble
    attr_reader :calls, :name, :service
    attr_accessor :computer_name, :path, :switch_name_resolver

    def initialize(*nics, name: nil, host_macs: [])
      @adapters = AdaptersDouble.new(*nics)
      @service = ServiceDouble.new(host_macs: host_macs)
      @calls = []
      @name = name
    end

    def id = '11111111-2222-3333-4444-555555555555'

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

  def build_cr(nics:, min: RANGE_MIN, max: RANGE_MAX, name: nil, host_macs: [])
    cr = ForemanHyperv::Hyperv.new(name: 'test-cr', url: 'http://hv.example:5985/wsman', user: 'u', password: 'p')
    host = stub('host', mac_address_minimum: min, mac_address_maximum: max)
    cr.stubs(:hypervisor).returns(host)
    [cr, VmDouble.new(*nics, name: name, host_macs: host_macs)]
  end

  # The client that builds the machine: it records the create and answers the
  # host's adapters, each with one count.
  class CreateFog
    attr_reader :creates, :adapter_reads

    def initialize(vm, host_macs: [])
      @vm = vm
      @host_macs = host_macs
      @creates = []
      @adapter_reads = 0
    end

    def new_vm_compound(**attrs)
      @creates << attrs
      { vm: {}, network_adapters: [], hard_drives: [], role_added: false }
    end

    def servers = self
    def load(_rows) = [@vm]

    def get_vm_network_adapter(**_options)
      @adapter_reads += 1
      @host_macs.map { |mac| { mac_address: mac } }
    end

    def macs = @creates.last[:network_adapters].pluck(:static_mac_address)
  end

  # Runs a create with one row per entry of +rows+; +nics+ are the adapters the
  # machine has afterwards. Answers the client and the machine.
  def create(rows, nics: [], ranges: [[RANGE_MIN, RANGE_MAX]], host_macs: [], foreman_macs: [], extra: {})
    vm = VmDouble.new(*nics, name: 'web01', host_macs: host_macs)
    fog = CreateFog.new(vm, host_macs: host_macs)
    cr = ForemanHyperv::Hyperv.new(name: 'test-cr', url: 'http://hv.example:5985/wsman', user: 'u', password: 'p')
    host = stub('host', name: 'hv.example', virtual_machine_path: 'C:\\VMs')
    host.stubs(:mac_address_minimum).returns(*ranges.map(&:first))
    host.stubs(:mac_address_maximum).returns(*ranges.map(&:last))
    cr.stubs(client: fog, hypervisor: host, assigned_macs_on_this_resource: foreman_macs)
    %i[validate_placement! validate_interfaces validate_volumes].each { |check| cr.stubs(check) }
    yield cr, vm if block_given?
    cr.create_vm({ name: 'web01', generation: 2, memory_startup: '1024', processor_count: '1', start: '0',
                   interfaces_attributes: rows.each_with_index.to_h { |row, i| [i.to_s, row] } }.merge(extra))
    [fog, vm]
  end

  # The addresses of the walk for web01, in order.
  def walk(count, min: RANGE_MIN, max: RANGE_MAX)
    span = mac_value(max) - mac_value(min) + 1
    Array.new(count) { |i| format('%012X', mac_value(min) + ((Zlib.crc32('web01') + i) % span)) }
  end

  UNREADABLE = ['', ''].freeze
  RESTART = [:start, [:stop, { turn_off: true }]].freeze

  def test_a_create_starts_at_the_name_and_skips_macs_the_host_and_foreman_hold
    held_by_host, held_by_foreman, *free = walk(4)

    fog, vm = create([{}, {}], host_macs: [held_by_host.scan(/../).join(':')], foreman_macs: [held_by_foreman])

    assert_equal free, fog.macs
    assert_equal 1, fog.adapter_reads, 'one host read serves every row'
    assert_equal [0, []], [vm.network_adapters.all_calls, vm.calls], 'a placed machine is not read or run again'
  end

  def test_no_two_adapters_share_a_mac_whichever_row_carries_the_registered_one
    registered, following = walk(2)

    [[{}, { mac: registered }], [{ mac: registered }, {}]].each do |rows|
      fog, = create(rows)

      assert_equal [registered, following].sort, fog.macs.sort
      assert_equal registered, fog.macs[rows.index { |row| row.key?(:mac) }], "Foreman's MAC always wins"
    end
  end

  def test_a_registered_mac_is_used_even_when_the_host_holds_it_or_the_range_is_unreadable
    fog, vm = create([{ mac: '00:15:5d:1f:d2:07' }], ranges: [UNREADABLE], host_macs: ['00155D1FD207'])

    assert_equal ['00155D1FD207'], fog.macs
    assert_equal [], vm.calls
  end

  def test_a_routed_create_uses_the_range_of_its_own_node
    range = %w[00155D2FD200 00155D2FD2FF]
    node = nil
    create([{}], extra: { computer_name: 'NODE2' }) do |cr, vm|
      node = CreateFog.new(vm)
      report = stub('node-host', name: 'NODE2', mac_address_minimum: range[0], mac_address_maximum: range[1])
      node.define_singleton_method(:hosts) { [report] }
      cr.stubs(node_override: nil, discover_node_address: 'node2.example', client_for_node: node,
               routed_config_root: 'C:\\VMs')
    end

    assert_equal walk(1, min: range[0], max: range[1]), node.macs
  end

  def test_an_adapter_the_create_could_not_place_is_pinned_afterwards
    refused, taken, free = walk(3)
    nic = NicDouble.new(dynamic: true, refuse: [refused])

    fog, vm = create([{}], nics: [nic], ranges: [UNREADABLE, [RANGE_MIN, RANGE_MAX]], host_macs: [taken])

    assert_equal [nil], fog.macs
    assert_equal [refused, free], nic.save_attempts
    assert_equal [1, []], [vm.network_adapters.all_calls, vm.calls]
  end

  def test_only_refused_writes_count_against_the_attempts
    limit = ForemanHyperv::Hyperv::MAC_ASSIGN_ATTEMPTS
    taken, tried = walk(20 + limit).each_slice(20).to_a.then { |head, *rest| [head, rest.flatten] }
    ranges = [UNREADABLE, [RANGE_MIN, RANGE_MAX]]

    last_one = NicDouble.new(dynamic: true, refuse: tried[0..-2])
    _fog, vm = create([{}], nics: [last_one], ranges: ranges, host_macs: taken)
    assert_equal [tried, []], [last_one.save_attempts, vm.calls]

    none = NicDouble.new(dynamic: true, refuse: tried)
    _fog, vm = create([{}], nics: [none], ranges: ranges, host_macs: taken)
    assert_equal RESTART, vm.calls
  end

  # Foreman runs its own power step after the create, so the machine ends on.
  def test_a_create_that_needs_the_restart_leaves_the_machine_off
    nic = NicDouble.new(dynamic: true)

    fog, vm = create([{}], nics: [nic], ranges: [UNREADABLE], extra: { start: '1' })

    assert_equal true, fog.creates.last[:start]
    assert_equal RESTART, vm.calls
    assert_not_predicate nic, :dynamic_mac_address_enabled
  end

  def test_a_range_smaller_than_the_machine_places_what_it_can
    placed = NicDouble.new(dynamic: false, mac: RANGE_MIN)
    left = NicDouble.new(dynamic: true)

    fog, vm = create([{}, {}], nics: [placed, left], ranges: [[RANGE_MIN, RANGE_MIN]])

    assert_equal [RANGE_MIN, nil], fog.macs
    assert_equal RANGE_MIN, placed.mac_address
    assert_equal RESTART, vm.calls, 'an address the machine already has is not offered to its other adapter'
  end

  def mac_value(hex)
    hex.to_i(16)
  end

  # The walk's first candidate for a machine: the name-derived start the
  # shipped walk computes, so a test can stage a refusal or a host-side MAC
  # exactly where the walk begins for the name it uses.
  def first_candidate(name)
    span = mac_value(RANGE_MAX) - mac_value(RANGE_MIN) + 1
    format('%012X', mac_value(RANGE_MIN) + (Zlib.crc32(name.to_s) % span))
  end

  def every_mac_in_range
    (mac_value(RANGE_MIN)..mac_value(RANGE_MAX)).map { |value| format('%012X', value) }
  end

  def test_dynamic_adapters_take_static_macs_from_the_host_range_without_a_restart
    first = NicDouble.new(dynamic: true)
    second = NicDouble.new(dynamic: true)
    cr, vm = build_cr(nics: [first, second])

    cr.send(:assign_static_macs, vm, vm.network_adapters.all)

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

  # A machine built on a routed node takes its static MACs from THAT
  # node's own administered range — read over the machine's own client —
  # never the endpoint's cached report. Every Hyper-V node administers its
  # own range, and a MAC borrowed from another node's bounds can collide on
  # the node the machine actually lands on.
  def test_a_routed_machine_reads_its_own_nodes_mac_range
    cr, vm = build_cr(nics: [NicDouble.new(dynamic: true)])
    node_host = stub('node-host', name: 'NODE2',
                                  mac_address_minimum: '00155D2FD200', mac_address_maximum: '00155D2FD2FF')
    node_service = stub('node-service', hosts: stub('hosts', first: node_host),
                                        get_vm_network_adapter: [])
    vm.stubs(:service).returns(node_service)

    cr.send(:assign_static_macs, vm, vm.network_adapters.all)

    nic = vm.network_adapters.first
    assert_not_predicate nic, :dynamic_mac_address_enabled
    assert_operator mac_value(nic.mac_address), :>=, mac_value('00155D2FD200'),
                    'the walk starts inside the target node\'s range'
    assert_operator mac_value(nic.mac_address), :<=, mac_value('00155D2FD2FF'),
                    'and stays inside the target node\'s bounds'
  end

  def test_the_walk_steps_over_a_mac_the_listener_refuses
    name = 'web01.example.com'
    refused = first_candidate(name)
    nic = NicDouble.new(dynamic: true, refuse: [refused])
    cr, vm = build_cr(nics: [nic], name: name)

    cr.send(:assign_static_macs, vm, vm.network_adapters.all)

    assert_equal 2, nic.save_attempts.size, 'the first candidate was refused and the walk moved on'
    assert_not_equal refused, nic.mac_address
    assert_equal [], vm.calls, 'a refused candidate is not a reason to restart'
  end

  def test_a_mac_the_machine_already_carries_is_not_offered_twice
    first = NicDouble.new(dynamic: false, mac: RANGE_MIN)
    second = NicDouble.new(dynamic: true)
    cr, vm = build_cr(nics: [first, second])

    cr.send(:assign_static_macs, vm, vm.network_adapters.all)

    assert_equal [], first.save_attempts, 'a static adapter is left exactly as it is'
    assert_not_equal RANGE_MIN, second.mac_address
    assert_equal [], vm.calls
  end

  def test_the_macs_foreman_answered_for_other_machines_are_stepped_over
    nic = NicDouble.new(dynamic: true)
    cr, vm = build_cr(nics: [nic])
    cr.stubs(:assigned_macs_on_this_resource).returns([RANGE_MIN])

    cr.send(:assign_static_macs, vm, vm.network_adapters.all)

    assert_equal 1, nic.save_attempts.size
    assert_not_equal RANGE_MIN, nic.mac_address,
                     'a MAC already answered for another machine of this resource is not offered again'
    assert_includes (mac_value(RANGE_MIN)..mac_value(RANGE_MAX)), mac_value(nic.mac_address)
    assert_equal [], vm.calls, 'an inventory collision stepped over is not a reason to restart'
  end

  def test_a_host_without_a_readable_range_falls_back_to_the_documented_cycle
    nic = NicDouble.new(dynamic: true)
    cr, vm = build_cr(nics: [nic], min: '', max: '')

    cr.send(:assign_static_macs, vm, vm.network_adapters.all)

    assert_includes vm.calls, :start
    assert_includes vm.calls, [:stop, { turn_off: true }]
    assert_not_predicate nic, :dynamic_mac_address_enabled
  end

  def test_an_adapter_whose_whole_walk_is_refused_falls_back_to_the_documented_cycle
    nic = NicDouble.new(dynamic: true, refuse: every_mac_in_range)
    cr, vm = build_cr(nics: [nic])

    cr.send(:assign_static_macs, vm, vm.network_adapters.all)

    assert_operator nic.save_attempts.size, :>=, ForemanHyperv::Hyperv::MAC_ASSIGN_ATTEMPTS,
                    'the walk spent its whole attempt budget on refusals before giving up'
    assert_includes vm.calls, :start, 'the exhausted walk hands the NIC to the populate-by-restart path'
    assert_includes vm.calls, [:stop, { turn_off: true }]
    assert_not_predicate nic, :dynamic_mac_address_enabled, 'the fallback cycle still pins the adapter'
  end

  def test_all_static_adapters_mean_no_assignment_and_no_restart_at_all
    nic = NicDouble.new(dynamic: false, mac: RANGE_MIN)
    cr, vm = build_cr(nics: [nic])

    cr.send(:assign_static_macs, vm, vm.network_adapters.all)

    assert_equal [], nic.save_attempts
    assert_equal [], vm.calls
  end

  def test_a_host_side_mac_at_the_walks_first_candidate_is_stepped_over
    # Machines built outside Foreman stay outside Foreman's NIC table; the
    # host-wide read is the only place their MACs are visible, and handing one
    # out again is the silent network collision the DB dedupe cannot see.
    name = 'web03.example.com'
    first = first_candidate(name)
    nic = NicDouble.new(dynamic: true)
    cr, vm = build_cr(nics: [nic], name: name, host_macs: [first])

    cr.send(:assign_static_macs, vm, vm.network_adapters.all)

    assert_not_equal first, nic.mac_address,
                     'a host-side MAC the walk would offer first is stepped over, not handed out twice'
    assert_equal 1, nic.save_attempts.size
    assert_equal [], vm.calls, 'stepping over a host-side MAC is not a reason to restart'
    assert_equal 1, vm.service.adapter_reads, 'the host-wide dedupe read happens once per create'
  end

  def test_sixteen_inventory_macs_do_not_exhaust_the_walk
    # The old walk offered 16 fixed slots (min + k*16); sixteen taken addresses
    # exhausted it and powered the machine on mid-create. The new walk steps
    # across the whole range, so the same inventory still leaves free addresses.
    old_ladder = Array.new(16) { |k| format('%012X', mac_value(RANGE_MIN) + (k * 16)) }
    nic = NicDouble.new(dynamic: true)
    cr, vm = build_cr(nics: [nic])
    cr.stubs(:assigned_macs_on_this_resource).returns(old_ladder)

    cr.send(:assign_static_macs, vm, vm.network_adapters.all)

    assert_equal 1, nic.save_attempts.size
    assert_not_includes old_ladder, nic.mac_address
    assert_includes (mac_value(RANGE_MIN)..mac_value(RANGE_MAX)), mac_value(nic.mac_address)
    assert_equal [], vm.calls, 'a spread walk finds a free address without the restart'
  end

  def test_when_every_candidate_is_taken_the_walk_falls_back_to_the_documented_cycle
    nic = NicDouble.new(dynamic: true)
    cr, vm = build_cr(nics: [nic], host_macs: every_mac_in_range)

    cr.send(:assign_static_macs, vm, vm.network_adapters.all)

    assert_includes vm.calls, :start, 'a walk that finds no free address falls back to the restart'
    assert_includes vm.calls, [:stop, { turn_off: true }]
    assert_not_predicate nic, :dynamic_mac_address_enabled, 'the fallback cycle still pins the adapter'
  end

  def test_the_walk_costs_one_adapter_read_and_one_host_read
    nic = NicDouble.new(dynamic: true)
    cr, vm = build_cr(nics: [nic])

    cr.send(:assign_static_macs, vm, vm.network_adapters.all)

    assert_equal 1, vm.network_adapters.all_calls, 'the gate, the taken set and the walk share one read'
    assert_equal 1, vm.service.adapter_reads, 'the host-wide dedupe read happens once per create'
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

  # Every separator spelling normalizes to the lower-case colon form; the
  # all-zero, malformed, and empty answers refuse as nil. The colon form used
  # to read as zero through to_i(16) — the string stops at the first colon.
  def test_normalize_mac_accepts_every_separator_spelling_and_refuses_the_rest
    adapter = FogExtensions::Hyperv::NetworkAdapter

    assert_equal '00:15:5d:01:02:03', adapter.normalize_mac('00:15:5D:01:02:03')
    assert_equal '00:15:5d:01:02:03', adapter.normalize_mac('00-15-5D-01-02-03')
    assert_equal '00:15:5d:01:02:03', adapter.normalize_mac('00155d010203')
    assert_nil adapter.normalize_mac('00:00:00:00:00:00')
    assert_nil adapter.normalize_mac('000000000000')
    assert_nil adapter.normalize_mac('invalid')
    assert_nil adapter.normalize_mac('')
    assert_nil adapter.normalize_mac(nil)
  end
end
