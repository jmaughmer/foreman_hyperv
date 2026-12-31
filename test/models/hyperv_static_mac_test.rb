# frozen_string_literal: true

require 'test_helper'
require 'active_support/test_case'
require 'zlib'

# Every adapter of a new machine is static: it has Foreman's registered MAC, or a
# free one of the host's range. These drive the create; the walk itself is covered
# by hyperv_mac_allocator_test.rb.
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
    @previous_cache = Rails.cache
    Rails.cache = ActiveSupport::Cache::MemoryStore.new
  end

  def teardown
    Rails.cache = @previous_cache if @previous_cache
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

  # Both read the inventories before either machine exists, and both walks start
  # at the same address.
  def test_two_overlapping_creates_pick_different_macs
    first, = create([{}, {}])
    second, = create([{}, {}])

    assert_equal walk(4), first.macs + second.macs
  end

  def test_an_overlapping_create_skips_a_mac_another_one_registered
    create([{ mac: walk(1).first }])
    other, = create([{}])

    assert_equal [walk(2).last], other.macs
  end

  def test_a_registered_mac_is_used_even_when_another_create_claimed_it
    claimed, = create([{}])
    again, = create([{ mac: claimed.macs.first }])

    assert_equal claimed.macs, again.macs
  end

  def test_the_walk_after_the_create_claims_too
    ranges = [UNREADABLE, [RANGE_MIN, RANGE_MAX]]
    nics = Array.new(2) { NicDouble.new(dynamic: true) }
    nics.each { |nic| create([{}], nics: [nic], ranges: ranges) }

    assert_equal walk(2), nics.map(&:mac_address)
  end

  def test_a_dead_cache_still_creates_a_machine
    dead = ActiveSupport::Cache::MemoryStore.new
    dead.define_singleton_method(:write) { |*, **| false }
    broken = ActiveSupport::Cache::MemoryStore.new
    broken.define_singleton_method(:write) { |*, **| raise 'the cache is down' }

    [dead, broken, ActiveSupport::Cache::NullStore.new].each do |cache|
      Rails.cache = cache
      fog, = create([{}, {}])

      assert_equal walk(2), fog.macs
    end
  end

  def test_a_range_with_only_claimed_addresses_is_still_used
    2.times do
      fog, vm = create([{}], ranges: [[RANGE_MIN, RANGE_MIN]])

      assert_equal [[RANGE_MIN], []], [fog.macs, vm.calls], 'a claim never sends a machine into the restart'
    end
  end

  def test_no_two_adapters_share_a_mac_whichever_row_carries_the_registered_one
    registered, following = walk(2)

    [[{}, { mac: registered }], [{ mac: registered }, {}]].each do |rows|
      Rails.cache.clear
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
      cr.node_routing.stubs(:discovered_address).returns('node2.example')
      cr.stubs(client_for_node: node,
               routed_config_root: 'C:\\VMs')
    end

    assert_equal walk(1, min: range[0], max: range[1]), node.macs
  end

  def test_adapters_the_create_could_not_place_are_pinned_afterwards
    refused, on_host, in_foreman, on_machine, *free = walk(6)
    static = NicDouble.new(dynamic: false, mac: on_machine)
    first = NicDouble.new(dynamic: true, refuse: [refused])
    second = NicDouble.new(dynamic: true)

    fog, vm = create([{}, {}, {}], nics: [static, first, second], ranges: [UNREADABLE, [RANGE_MIN, RANGE_MAX]],
                                   host_macs: [on_host], foreman_macs: [in_foreman])

    assert_equal [nil, nil, nil], fog.macs
    assert_equal [[], [refused, free[0]], [free[1]]], [static, first, second].map(&:save_attempts)
    assert_equal [], [static, first, second].select(&:dynamic_mac_address_enabled)
    assert_equal [], vm.calls, 'a refused address is no reason to restart'
  end

  def test_a_machine_on_another_node_is_pinned_from_that_nodes_range
    range = %w[00155D2FD200 00155D2FD2FF]
    nic = NicDouble.new(dynamic: true)
    create([{}], nics: [nic], ranges: [UNREADABLE]) do |_cr, vm|
      report = stub('node-host', name: 'NODE2', mac_address_minimum: range[0], mac_address_maximum: range[1])
      vm.service.define_singleton_method(:hosts) { [report] }
    end

    assert_equal walk(1, min: range[0], max: range[1]), nic.save_attempts
  end

  def test_only_refused_writes_count_against_the_attempts
    limit = ForemanHyperv::Hyperv::MAC_ASSIGN_ATTEMPTS
    taken, tried = walk(20 + limit).each_slice(20).to_a.then { |head, *rest| [head, rest.flatten] }
    ranges = [UNREADABLE, [RANGE_MIN, RANGE_MAX]]

    # Both creates have to walk the same addresses, so nothing keeps a claim.
    Rails.cache = ActiveSupport::Cache::NullStore.new
    last_one = NicDouble.new(dynamic: true, refuse: tried[0..-2])
    _fog, vm = create([{}], nics: [last_one], ranges: ranges, host_macs: taken)
    assert_equal [tried, []], [last_one.save_attempts, vm.calls]

    none = NicDouble.new(dynamic: true, refuse: tried)
    _fog, vm = create([{}], nics: [none], ranges: ranges, host_macs: taken)
    assert_equal RESTART, vm.calls
  end

  def test_a_create_that_needs_the_restart_ends_with_a_running_machine
    nic = NicDouble.new(dynamic: true)

    fog, vm = create([{}], nics: [nic], ranges: [UNREADABLE], extra: { start: '1' })

    assert_equal false, fog.creates.last[:start], 'the addresses are assigned while the machine is off'
    assert_equal RESTART + [:start], vm.calls
    assert_not_predicate nic, :dynamic_mac_address_enabled
  end

  def test_a_machine_that_cannot_get_its_addresses_is_removed_again
    nic = NicDouble.new(dynamic: true)
    removed = []

    assert_raises(Fog::Errors::Error) do
      create([{}], nics: [nic], ranges: [UNREADABLE], extra: { start: '1' }) do |cr, vm|
        vm.define_singleton_method(:start) { raise Fog::Errors::Error, 'no memory' }
        cr.define_singleton_method(:rollback_compound_failure) { |reply, **_place| removed << reply[:vm_id] }
      end
    end

    assert_equal ['11111111-2222-3333-4444-555555555555'], removed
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

  def test_the_walk_costs_one_adapter_read_and_one_host_read
    nic = NicDouble.new(dynamic: true)

    fog, vm = create([{}], nics: [nic], ranges: [UNREADABLE, [RANGE_MIN, RANGE_MAX]])

    assert_equal 1, vm.network_adapters.all_calls, 'the gate, the taken set and the walk share one read'
    assert_equal 1, fog.adapter_reads, 'the walk before the create reads the host once'
    assert_equal 1, vm.service.adapter_reads, 'and so does the walk after it'
  end

  # The writer an operator-spoken MAC rides: the create writes and the edit
  # path's mac ||= both land here, and fog puts a MAC on the wire only when
  # the dynamic flag is off — so the flag rides the write, and an all-zero
  # MAC ("unset") never flips it.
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
    assert_equal ['00155D010203', nil], [adapter.bare_mac('00-15-5d-01-02-03'), adapter.bare_mac('00:00:00:00:00:00')]
  end
end
