# frozen_string_literal: true

require 'test_helper'
require 'active_support/test_case'
require 'tmpdir'
require 'fileutils'
require 'mocha/minitest'
require 'fog/hyperv'
require_relative '../support/scvmm_bootdisk_double'
require_relative '../support/fake_cache_store'
require_relative '../support/ride_claims'

# The ISO on the node must not outlive its machine, whichever of the delete and the transfer
# finishes first.
class HypervBootdiskCleanupTest < ActiveSupport::TestCase
  include TestSupport::RideClaims

  UUID = '1c51c4ee-df90-4cee-a9f7-218888711248'
  SCVMM_ID = '2b7d9e01-4c6a-4f88-9d21-0a5c3e7f6b42'
  NODE = 'node-a1'
  ISO_NAME = 'host.example.com.iso'
  FOLDER = 'C:\\ClusterStorage\\Volume1\\VirtualMachines\\web1'
  ISO_PATH = "#{FOLDER}\\#{ISO_NAME}".freeze

  class Control < TestSupport::ScvmmBootdiskControlDouble
    def remove_scvmm_vm(**kwargs)
      @calls << [:remove_scvmm_vm, kwargs]
      { removed: true }
    end
  end

  class LogCapture
    attr_reader :lines

    def initialize = @lines = []
    %i[debug info warn error].each { |level| define_method(level) { |text| @lines << "#{level}: #{text}" } }
  end

  setup do
    @previous_cache = Rails.cache
    Rails.cache = TestSupport::FakeCacheStore.new
    @dirs = Array.new(3) { Dir.mktmpdir('bd-cleanup') }
    ForemanHyperv::BootdiskTransfer.served_root = @dirs[0]
    ForemanHyperv::BootdiskTransfer.staging_root = @dirs[1]
    ForemanHyperv::BootdiskTransfer.stubs(:pull_url_reachable?).returns(true)
    Setting.stubs(:[]).returns('http://foreman.test')
    Setting.stubs(:[]).with(:hyperv_bootdisk_pull_ca_thumbprint).returns('')
    Setting.stubs(:[]).with(:hyperv_bootdisk_pull_base_url).returns('')
    Setting.stubs(:[]).with(:hyperv_bootdisk_allow_http_pull).returns(true)

    @control = Control.new
    @node = TestSupport::ScvmmBootdiskNodeDouble.new
    @log = LogCapture.new
    @machine = TestSupport::ScvmmBootdiskMachineDouble.new(UUID, control: @control, path: "#{FOLDER}\\web1")
    @cr = build_cr
  end

  teardown do
    ForemanHyperv::BootdiskTransfer.served_root = nil
    ForemanHyperv::BootdiskTransfer.staging_root = nil
    @dirs.each { |dir| FileUtils.remove_entry(dir) if File.directory?(dir) }
    Rails.cache = @previous_cache
  end

  def build_cr
    cr = ForemanHyperv::Hyperv.new(name: 'scvmm-cr', url: 'http://vmm.example.com:5985/wsman', user: 'u', password: 'p')
    cr.hyperv_management_mode = 'scvmm'
    cr.stubs(id: 7, client: @control, cluster_endpoint?: false, logger: @log)
    cr.stubs(:scvmm_fabric).returns(clusters: [], hosts: [],
                                    csvs: [{ cluster_name: 'c', name: 'Volume1', capacity: 1, free_space: 1 }])
    cr.scvmm_job_completion.stubs(:read_ready).returns('state' => 'ready', 'vm_id' => UUID)
    cr.stubs(:client_for_node).with(NODE).returns(@node)
    cr.stubs(:find_real_vm_by_uuid).returns(@machine)
    cr
  end

  def seed_transfer(vm_id = UUID)
    iso = File.join(@dirs[2], ISO_NAME)
    File.binwrite(iso, 'ISO-PAYLOAD')
    staged = ForemanHyperv::BootdiskTransfer.stage(iso, machine: vm_id)
    seed_ride(vm_id, { scvmm_id: vm_id, iso_filename: ISO_NAME, url: staged.url, nonce: staged.nonce,
                       sha256: staged.sha256, bytes: staged.bytes })
  end

  def machine_is_gone!
    @cr.stubs(:find_real_vm_by_uuid).raises(ActiveRecord::RecordNotFound)
  end

  def swept
    @node.calls.select { |call| call.first == :remove_files }
         .flat_map { |_, targets, node| targets.map { |target| [target[:path], target[:root], node] } }
  end

  test 'a delete during the build removes the ISO from the node that got it' do
    finish_ride(@cr, seed_transfer)
    assert_empty swept, 'a mounted disc stays while the machine is there'

    assert @cr.destroy_vm(UUID)

    assert_equal [[ISO_PATH, FOLDER, NODE]], swept
    assert_nil @cr.bootdisk_ride.read_file(UUID)
  end

  test 'a delete under the create id finds the ISO too' do
    finish_ride(@cr, seed_transfer(SCVMM_ID))

    assert @cr.destroy_vm(SCVMM_ID)

    assert_equal [[ISO_PATH, FOLDER, NODE]], swept
    assert_nil @cr.bootdisk_ride.read_file(SCVMM_ID)
    assert_nil @cr.bootdisk_ride.read_file(UUID), 'the record under the other id goes as well'
  end

  test 'a machine with Secure Boot gets the template that Linux media needs' do
    { On: 'MicrosoftUEFICertificateAuthority', Off: nil, RuntimeError.new('down') => nil }.each do |answer, template|
      @node.secure_boot = answer
      finish_ride(@cr, seed_transfer)

      assert_equal template, @node.calls.reverse.find { |call| call.first == :attach_vm_boot_dvd }[3], answer.inspect
    end
    assert_includes @node.calls, [:firmware, UUID, NODE, :UEFI]
  end

  test 'a transfer that lands after the delete removes its own file' do
    claim = seed_transfer
    test = self
    @node.define_singleton_method(:attach_vm_boot_dvd) do |**_|
      test.machine_is_gone!
      raise Fog::Errors::NotFound, 'no virtual machine matches'
    end

    assert_raises(Fog::Errors::NotFound) { finish_ride(@cr, claim) }

    assert_equal [[ISO_PATH, FOLDER, NODE]], swept
  end

  test 'a transfer that fails on a machine that still answers leaves the file to the delete' do
    claim = seed_transfer
    @node.define_singleton_method(:attach_vm_boot_dvd) { |**_| raise 'the attach failed' }

    assert_raises(RuntimeError) { finish_ride(@cr, claim) }
    assert_empty swept, 'the disc may be mounted'

    assert @cr.destroy_vm(UUID)
    assert_equal [[ISO_PATH, FOLDER, NODE]], swept
  end

  test 'a delete goes through and names the file when the node does not answer' do
    finish_ride(@cr, seed_transfer)
    @node.define_singleton_method(:remove_files) { |**_| raise 'node down' }

    assert @cr.destroy_vm(UUID)

    assert(@log.lines.any? { |line| line.start_with?('warn') && line.include?(ISO_PATH) }, @log.lines.inspect)
    assert_not_nil @cr.bootdisk_ride.read_file(UUID)
  end

  test 'a machine without a boot disk costs its delete no node call' do
    assert @cr.destroy_vm(UUID)

    assert_empty @node.calls
  end

  test 'the end of a build removes the ISO from the folder of the machine, not only from the roots' do
    finish_ride(@cr, seed_transfer)

    assert @cr.iso_delete("/tmp/foreman-d0x/#{ISO_NAME}", UUID)

    assert_includes swept, [ISO_PATH, FOLDER, NODE]
    assert_nil @cr.bootdisk_ride.read_file(UUID), 'the later delete has nothing left to do'
  end

  test 'direct mode sweeps over the client the machine was read through' do
    @cr.hyperv_management_mode = nil
    @cr.bootdisk_ride.record_file(UUID, path: ISO_PATH, node: NODE)
    machine = Struct.new(:service, :computer_name).new(@node, NODE)
    @cr.expects(:client_for_node).never

    @cr.send(:discard_bootdisk, UUID, server: machine)

    assert_equal [[ISO_PATH, FOLDER, NODE]], swept
  end

  test 'direct mode reaches the recorded cluster node when the machine is already gone' do
    @cr.hyperv_management_mode = nil
    @cr.stubs(:cluster_endpoint?).returns(true)
    @cr.bootdisk_ride.record_file(UUID, path: ISO_PATH, node: NODE)

    @cr.send(:discard_bootdisk, UUID)

    assert_equal [[ISO_PATH, FOLDER, NODE]], swept
  end
end
