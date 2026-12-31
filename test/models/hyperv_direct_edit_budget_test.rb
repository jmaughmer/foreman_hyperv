# frozen_string_literal: true

require 'test_helper'
require 'active_support/test_case'
require 'mocha/minitest'
require 'fog/hyperv'
require_relative '../support/awakened_fog'
require_relative '../support/winrm_budget_helper'

# How many calls one edit of a direct mode machine makes. The fog client is the real one, and
# only its connection is replaced, so every call that it would send is counted.
class HypervDirectEditBudgetTest < ActiveSupport::TestCase
  include WinRmBudgetHelper

  VM_ID = '416e49fd-28dd-413c-9743-aa3e69e4807d'
  FOLDER = 'C:\\VMs\\web1'
  NICS = Array.new(2) { |n| "Microsoft:#{VM_ID.upcase}\\6FDBD090-5B0C-47AE-872C-A5BD622E807#{n}" }.freeze
  DISKS = Array.new(3) { |n| "Microsoft:#{VM_ID.upcase}\\33972D26-7EE4-49E8-8C11-C5F761133946\\0\\#{n}\\D" }.freeze

  Output = Struct.new(:stdout, :stderr, :exitcode)

  module CountedConnection
    def recorded_shells = @recorded_shells ||= []
    def recorded_wql = @recorded_wql ||= []

    def run_wql(query, **)
      recorded_wql << query
      {}
    end

    def run_cmdlist(commands, skip_json: false, **)
      text = commands.flatten.grep(String).join('; ')
      recorded_shells << text
      return Output.new(size_lines, '', 0) if skip_json

      answer(text)
    end

    private

    def size_lines
      Array.new(3) { |n| "#{FOLDER}\\disk#{n}.vhdx|#{10.gigabytes}" }.join("\n")
    end

    def answer(text)
      case text
      when /VMNetworkAdapterVlan/ then { operation_mode: 0, access_vlan_id: 0 }
      when /VMNetworkAdapter/
        NICS.each_with_index.map do |id, n|
          { id: id, vm_id: VM_ID, name: "nic#{n}", switch_name: 'lan', computer_name: 'node1',
            mac_address: "00155D00000#{n}", dynamic_mac_address_enabled: false, is_legacy: false }
        end
      when /VMHardDiskDrive/
        DISKS.each_with_index.map do |id, n|
          { id: id, vm_id: VM_ID, path: "#{FOLDER}\\disk#{n}.vhdx", computer_name: 'node1',
            controller_type: 1, controller_number: 0, controller_location: n }
        end
      when /VHD/
        { disk_identifier: VM_ID, path: "#{FOLDER}\\disk0.vhdx", size: 10.gigabytes, computer_name: 'node1' }
      when /VM\b/
        { id: VM_ID, name: 'web1', state: 3, generation: 2, path: FOLDER, computer_name: 'node1',
          processor_count: 1, memory_startup: 1.gigabyte, dynamic_memory_enabled: false, notes: 'old' }
      else {}
      end
    end
  end

  def build_cr
    @fog = TestSupport::AwakenedFog.real.new(hyperv_endpoint: 'http://node1.example.com:5985/wsman',
                                             hyperv_username: 'u', hyperv_password: 'p')
    @fog.extend(CountedConnection)
    cr = ForemanHyperv::Hyperv.new(name: 'cr', url: 'http://node1.example.com:5985/wsman', user: 'u', password: 'p')
    # What the edit reads about the host is cached in a real request.
    cr.stubs(client: @fog, validate_placement!: nil, storage_roots: ['C:\\VMs'], cluster_endpoint?: false)
    cr.stubs(:find_vm_for_change).returns(
      @fog.servers.new(id: VM_ID, name: 'web1', state: :Off, generation: :UEFI, path: FOLDER, computer_name: 'node1',
                       processor_count: 1, memory_startup: 1.gigabyte, dynamic_memory_enabled: false, notes: 'old')
    )
    cr
  end

  def edit
    { processor_count: '2', notes: 'new',
      interfaces_attributes: NICS.each_with_index.to_h do |id, n|
        [n.to_s, { mac: "00:15:5d:00:00:0#{n}",
                   compute_attributes: { identity: id, vlan_operation_mode: 'Access', access_vlan_id: '7' } }]
      end,
      volumes_attributes: DISKS.each_with_index.to_h do |id, n|
        [n.to_s, { id: id, basename: "disk#{n}", size_bytes: 20.gigabytes }]
      end }
  end

  def test_an_edit_of_two_adapters_and_three_disks
    cr = build_cr
    assert_max_winrm_calls(@fog, **BUDGETS[:direct_save_adapters_and_disks]) { cr.save_vm(VM_ID, edit) }

    writes = @fog.recorded_shells.map { |text| text[/(Set|Resize|New)-VM?\w+/] }.compact.tally
    assert_equal({ 'Set-VMNetworkAdapterVlan' => 2, 'Resize-VHD' => 3, 'Set-VM' => 1 }, writes,
                 'the edit must write every change, or this test counts nothing')
  end
end
