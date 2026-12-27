# frozen_string_literal: true

require 'test_helper'

# An adapter that an edit adds to a direct machine is static from the start, like the
# adapters of a new machine. The restart that a create falls back to never happens here.
class HypervAddedAdapterMacTest < ActiveSupport::TestCase
  RANGE_MIN = '00155D1FD200'
  RANGE_MAX = '00155D1FD2FF'
  NIC_ID = 'Microsoft:4764334D-E001-4176-82EE-5594EC9B530E\\1'

  class Adapters
    attr_reader :built

    def initialize(existing)
      @existing = existing
      @built = []
    end

    def all
      @existing
    end

    def new
      Fog::Hyperv::Compute::NetworkAdapter.new.tap do |nic|
        nic.define_singleton_method(:save) { true }
        @built << nic
      end
    end
  end

  Machine = Struct.new(:name, :network_adapters, :state, :generation, keyword_init: true)

  setup do
    @previous_cache = Rails.cache
    Rails.cache = ActiveSupport::Cache::MemoryStore.new
    @cr = ForemanHyperv::Hyperv.new(name: 'cr', url: 'http://hv01.lab.example.com:5985/wsman',
                                    user: 'admin@lab.example.com', password: 'password')
    @cr.stubs(:client).returns(Object.new)
    @cr.stubs(:mac_inventory_on).returns([])
    @cr.stubs(:assigned_macs_on_this_resource).returns([])
    @cr.stubs(:host_mac_range).returns([RANGE_MIN.to_i(16), RANGE_MAX.to_i(16)])
    @cr.expects(:populate_macs_by_restart).never
  end

  teardown { Rails.cache = @previous_cache }

  def edit(*rows, existing: [])
    adapters = Adapters.new(existing)
    machine = Machine.new(name: 'web01', network_adapters: adapters, state: :Running, generation: :BIOS)
    attributes = rows.each_with_index.to_h { |row, index| [index.to_s, row] }
    @cr.send(:update_interfaces, machine, interfaces_attributes: attributes)
    adapters.built
  end

  def static_macs(adapters)
    assert_equal [], adapters.select(&:dynamic_mac_address_enabled), 'every added adapter is static'
    adapters.map(&:mac)
  end

  test 'an added adapter without a MAC gets a free one of the range' do
    mac = static_macs(edit({ compute_attributes: {} })).first

    assert_includes (RANGE_MIN..RANGE_MAX), mac.delete(':').upcase
  end

  test 'two added adapters get two addresses' do
    macs = static_macs(edit({ compute_attributes: {} }, { compute_attributes: {} }))

    assert_equal 2, macs.uniq.size
  end

  test 'an address that is in use on the host is skipped' do
    first = static_macs(edit({ compute_attributes: {} })).first
    Rails.cache.clear
    @cr.stubs(:mac_inventory_on).returns([first])

    assert_not_equal first, static_macs(edit({ compute_attributes: {} })).first
  end

  test 'an address that the same edit gives to another adapter is skipped' do
    first = static_macs(edit({ compute_attributes: {} })).first
    Rails.cache.clear
    existing = Fog::Hyperv::Compute::NetworkAdapter.new(id: NIC_ID)
    existing.define_singleton_method(:save) { true }

    added = edit({ id: '5', mac: first, compute_attributes: { identity: NIC_ID } }, { compute_attributes: {} },
                 existing: [existing])

    assert_not_equal first, static_macs(added).first
  end

  test 'a MAC that the request names is kept, under every key it can have' do
    mac = '02:00:00:00:00:01'
    [{ mac: mac, compute_attributes: {} }, { compute_attributes: { mac: mac } },
     { compute_attributes: { mac_address: mac } }, { mac: mac }].each do |row|
      assert_equal [mac], static_macs(edit(row)), row.inspect
    end
  end

  test 'without a free address the edit is refused and nothing is added' do
    @cr.stubs(:host_mac_range).returns(nil)
    adapters = Adapters.new([])
    machine = Machine.new(name: 'web01', network_adapters: adapters, state: :Running, generation: :BIOS)

    error = assert_raises(ForemanHyperv::OperationRefused) do
      @cr.send(:update_interfaces, machine, interfaces_attributes: { '0' => { compute_attributes: {} } })
    end

    assert_match(/No free MAC address/, error.message)
    assert_empty adapters.built
  end

  test 'an edit that adds nothing reads no MAC inventory' do
    @cr.expects(:mac_inventory_on).never

    assert_empty edit({ id: '7', compute_attributes: {} }, { _destroy: '1', compute_attributes: {} })
  end
end
