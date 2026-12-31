# frozen_string_literal: true

require 'test_helper'
require 'active_support/test_case'

# The association walk's SCVMM arm: ONE shell answers every machine's
# adapter MACs, the read memoizes once per walk, and a failed batch answers
# the per-machine read — never a re-run per machine.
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

# A fog double answering the batch adapter read, counting the calls.
class AdapterFog
  attr_reader :calls

  def initialize(adapters:, error: nil)
    @adapters = adapters
    @error = error
    @calls = 0
  end

  def get_scvmm_vm_network_adapters # rubocop:disable Naming/AccessorMethodName -- the contract names the read
    @calls += 1
    raise @error if @error

    @adapters
  end
end

class HypervScvmmAssociationTest < ActiveSupport::TestCase
  alias assert_not refute

  CR_URL = 'http://vmm.example:5985/wsman'
  VM_GUID = 'a1b2c3d4-e5f6-4a7b-8c9d-0e1f2a3b4c80'
  OTHER_GUID = 'b2c3d4e5-f6a7-4b8c-9d0e-1f2a3b4c5d6e'

  def build_scvmm_cr(adapters:, error: nil)
    cr = ForemanHyperv::Hyperv.new(name: 'scvmm-cr', url: CR_URL, user: 'u', password: 'p')
    cr.hyperv_management_mode = 'scvmm'
    cr.stubs(:client).returns(AdapterFog.new(adapters: adapters, error: error))
    cr
  end

  def machine(guid, macs)
    vm = stub('vm', id: guid, computer_name: 'node1')
    vm.stubs(:network_adapters).returns(macs.map { |mac| stub('nic', mac: mac) })
    vm
  end

  def test_the_walk_matches_on_the_one_batch_read
    adapters = [
      { vm_id: VM_GUID, scvmm_id: 'scvmm-1', mac_address: '00155DAA0B0C' },
      { vm_id: OTHER_GUID, scvmm_id: 'scvmm-2', mac_address: '00:15:5D:AA:0B:0D' },
      { vm_id: nil, scvmm_id: 'scvmm-3', mac_address: '00155DAA0B0E' },
      { vm_id: VM_GUID, scvmm_id: 'scvmm-1', mac_address: '000000000000' }
    ]
    cr = build_scvmm_cr(adapters: adapters)
    cr.expects(:associate_by).with('mac', ['00:15:5d:aa:0b:0c']).returns('the-host')

    assert_equal 'the-host', cr.associated_host(machine(VM_GUID, []))
  end

  def test_the_batch_memoizes_once_across_the_walk
    adapters = [
      { vm_id: VM_GUID, scvmm_id: 'scvmm-1', mac_address: '00155DAA0B0C' },
      { vm_id: OTHER_GUID, scvmm_id: 'scvmm-2', mac_address: '00155DAA0B0D' }
    ]
    cr = build_scvmm_cr(adapters: adapters)
    cr.expects(:associate_by).with('mac', ['00:15:5d:aa:0b:0c']).returns('the-first-host')
    cr.expects(:associate_by).with('mac', ['00:15:5d:aa:0b:0d']).returns('the-second-host')

    assert_equal 'the-first-host', cr.associated_host(machine(VM_GUID, []))
    assert_equal 'the-second-host', cr.associated_host(machine(OTHER_GUID, []))
    assert_equal 1, cr.client.calls, 'one shell for the whole walk — never per machine'
  end

  def test_a_failed_batch_answers_the_per_machine_read_once
    cr = build_scvmm_cr(adapters: [], error: Fog::Hyperv::Errors::ServiceError.new('no answer'))
    cr.expects(:associate_by).with('mac', ['00:15:5d:aa:0b:0c']).twice.returns('the-host')
    vm = machine(VM_GUID, ['00:15:5d:aa:0b:0c'])

    assert_equal 'the-host', cr.associated_host(vm)
    cr.associated_host(vm)

    assert_equal 1, cr.client.calls, 'the failed batch is never re-run per machine — ' \
                                     'the per-machine read covers every walk, locally'
  end
end
