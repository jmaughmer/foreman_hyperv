# frozen_string_literal: true

require 'test_helper'
require 'active_support/test_case'
require 'tmpdir'
require 'fileutils'
require_relative '../support/scvmm_bootdisk_double'

# The SCVMM hybrid bootdisk: the control plane owns the model, the owning
# Hyper-V node owns the data plane. Every SCVMM arm answers super in direct
# mode (the existing node-addressing and bootdisk suites ARE the direct gate
# this file leans on); this file pins the SCVMM arms — the node addressing
# (overrides first, then the fabric-reported identity, the TLS refusal
# ladder kept whole), the D-P5-1 storage-root derivation (canonical CSV
# mounts from the cached fabric at 0 extra shells; the machine's own
# reported Location parent as the per-machine hosting evidence), the
# refresh sync (attach mandatory, eject best-effort), and the ride power-on
# via the control plane's start verb. No SCVMM server exists until Phase 7,
# so the whole surface is mock/contract-proven.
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

# A logger double that records the warnings, so a dropped CSV root's
# self-naming is asserted, not inferred (the section decode's own idiom).
class CsvDropRecorder
  attr_reader :warnings

  def initialize
    @warnings = []
  end

  def warn(message)
    @warnings << message.to_s
  end
end

class HypervScvmmBootdiskTest < ActiveSupport::TestCase
  alias assert_not refute

  UUID = '1c51c4ee-df90-4cee-a9f7-218888711248'
  CR_URL = 'http://vmm.example.com:5985/wsman'
  NODE = 'node-a1'
  NODE_FQDN = 'node-a1.example.com'
  CSV_ROOT = 'C:\\ClusterStorage\\Volume1'
  ISO_NAME = 'host.example.com.iso'

  TICKET_KEY = "foreman_hyperv/bootdisk_pull/#{UUID}".freeze
  POWER_KEY = "foreman_hyperv/bootdisk_power/#{UUID}".freeze
  TASK_KEY = "foreman_hyperv/bootdisk_task/#{UUID}".freeze
  ATTACH_KEY = "foreman_hyperv/bootdisk_attach/#{UUID}".freeze

  # The identity seam (ADR 0003 §7 decision 20): the BootdiskPull ticket froze
  # the create-recorded SCVMM .Id (SCVMM_ID) while the machine's current
  # identity is the Hyper-V VMId (UUID). The pull attaches under the resolved
  # id; the claim retires under the frozen one.
  SCVMM_ID = '2b7d9e01-4c6a-4f88-9d21-0a5c3e7f6b42'
  STALE_TICKET_KEY = "foreman_hyperv/bootdisk_pull/#{SCVMM_ID}".freeze
  STALE_POWER_KEY = "foreman_hyperv/bootdisk_power/#{SCVMM_ID}".freeze
  STALE_TASK_KEY = "foreman_hyperv/bootdisk_task/#{SCVMM_ID}".freeze

  def setup
    unless FOREMAN_BOOT || (defined?(Rails) && Rails.application)
      skip 'Needs a booted Foreman (rake test:plugins): these cover the SCVMM hybrid bootdisk.'
    end
    begin
      require 'mocha/minitest'
    rescue LoadError
      skip 'mocha is not available outside the Foreman bundle.'
    end
    @served = Dir.mktmpdir('bd-scvmm-served')
    @staging = Dir.mktmpdir('bd-scvmm-staging')
    ForemanHyperv::BootdiskTransfer.served_root = @served
    ForemanHyperv::BootdiskTransfer.staging_root = @staging
    Setting.stubs(:[]).returns('http://foreman.test')
    Setting.stubs(:[]).with(:hyperv_bootdisk_pull_base_url).returns('')
    ForemanHyperv::BootdiskTransfer.stubs(:pull_url_reachable?).returns(true)
  end

  teardown do
    ForemanHyperv::BootdiskTransfer.served_root = nil
    ForemanHyperv::BootdiskTransfer.staging_root = nil
    [TICKET_KEY, POWER_KEY, TASK_KEY, ATTACH_KEY, STALE_TICKET_KEY, STALE_POWER_KEY,
     STALE_TASK_KEY].each { |key| Rails.cache.delete(key) }
    FileUtils.remove_entry(@served) if @served && File.directory?(@served)
    FileUtils.remove_entry(@staging) if @staging && File.directory?(@staging)
  end

  # ---- the world ----------------------------------------------------------------

  CLUSTER_ROWS = [{ id: 'cluster-1', name: 'cluster-a.example.com' }].freeze
  CSV_ROWS = [
    { cluster_name: 'cluster-a.example.com', name: 'Volume1', capacity: 100, free_space: 50 },
    { cluster_name: 'cluster-a.example.com', name: 'Volume2', capacity: 200, free_space: 100 }
  ].freeze
  HOST_ROWS = [
    { id: 'host-1', computer_name: NODE, name: NODE, fqdn: NODE_FQDN, host_cluster_id: 'cluster-1' }
  ].freeze

  def build_cr(overrides: nil, url: CR_URL, csvs: CSV_ROWS, hosts: HOST_ROWS, control: nil)
    cr = ForemanHyperv::Hyperv.new(name: 'scvmm-cr', url: url, user: 'u', password: 'p')
    cr.hyperv_management_mode = 'scvmm'
    cr.hyperv_node_overrides = overrides if overrides
    cr.stubs(:id).returns(7) # a persisted resource: the ticket and cache keys ride it
    control ||= TestSupport::ScvmmBootdiskControlDouble.new
    cr.stubs(:client).returns(control)
    cr.stubs(:scvmm_fabric).returns(clusters: CLUSTER_ROWS, csvs: csvs, hosts: hosts)
    cr.stubs(:cluster_endpoint?).returns(false)
    [cr, control]
  end

  def build_ride(cr, node: nil)
    node ||= TestSupport::ScvmmBootdiskNodeDouble.new
    cr.stubs(:client_for_node).with(NODE).returns(node)
    node
  end

  # The composed node client's option bag, exactly: the D1 pin is the
  # absence of every SCVMM key — an exact-hash expectation fails on any
  # extra key, so the data plane's direct shape stays provable.
  def node_client_options(endpoint, ssl_verify: nil)
    options = { provider: :HyperV, hyperv_endpoint: endpoint,
                hyperv_username: 'u', hyperv_password: 'p',
                hyperv_operation_timeout: 90, hyperv_receive_timeout: 120 }
    options[:hyperv_ssl_verify] = false if ssl_verify == false
    options
  end

  # ---- the node addressing (finding 6): overrides first, then the fabric ----

  def test_the_node_client_composes_at_the_fabrics_fqdn_and_stays_direct_mode
    cr, = build_cr
    sentinel = Object.new
    Fog::Compute.expects(:new).once.with(
      node_client_options("http://#{NODE_FQDN}:5985/wsman")
    ).returns(sentinel)

    assert_same sentinel, cr.client_for_node(NODE)
  end

  def test_the_override_map_wins_over_the_fabric_identity
    cr, = build_cr(overrides: "#{NODE} = node-override.example.com:5986")
    sentinel = Object.new
    Fog::Compute.expects(:new).once.with(
      node_client_options('http://node-override.example.com:5986/wsman')
    ).returns(sentinel)

    assert_same sentinel, cr.client_for_node(NODE)
  end

  def test_a_bare_override_host_inherits_the_cr_port
    cr, = build_cr(overrides: "#{NODE} = node-override.example.com")
    sentinel = Object.new
    Fog::Compute.expects(:new).once.with(
      node_client_options('http://node-override.example.com:5985/wsman')
    ).returns(sentinel)

    assert_same sentinel, cr.client_for_node(NODE)
  end

  def test_a_fabric_row_without_an_fqdn_rides_the_computer_name
    hosts = [{ id: 'host-1', computer_name: NODE, name: NODE, fqdn: '' }]
    cr, = build_cr(hosts: hosts)
    sentinel = Object.new
    Fog::Compute.expects(:new).once.with(
      node_client_options("http://#{NODE}:5985/wsman")
    ).returns(sentinel)

    assert_same sentinel, cr.client_for_node(NODE)
  end

  def test_a_fabric_naming_neither_identity_refuses_before_any_dial
    hosts = [{ id: 'host-1', computer_name: '', name: '', fqdn: '' }]
    cr, = build_cr(hosts: hosts)
    Fog::Compute.expects(:new).never

    error = assert_raises(ForemanHyperv::OperationRefused) { cr.client_for_node(NODE) }
    assert_includes error.message, NODE, 'the refusal names the node it could not address'
    assert_includes error.message, 'hyperv_node_overrides', 'the refusal names the operator hatch'
  end

  def test_the_https_ladder_refuses_without_a_named_ca_trust
    cr, = build_cr(url: 'https://vmm.example.com:5985/wsman')
    Fog::Compute.expects(:new).never

    error = assert_raises(ForemanHyperv::OperationRefused) { cr.client_for_node(NODE) }
    assert_includes error.message, 'hyperv_ca_trust_path', 'the trust rung names what is missing'
    assert_includes error.message, NODE_FQDN, 'the refusal names the endpoint it refused to compose'
  end

  def test_the_https_ladder_composes_under_the_explicit_opt_out
    cr, = build_cr(url: 'https://vmm.example.com:5985/wsman')
    cr.hyperv_ssl_verify = false
    sentinel = Object.new
    Fog::Compute.expects(:new).once.with(
      node_client_options("https://#{NODE_FQDN}:5985/wsman", ssl_verify: false)
    ).returns(sentinel)

    assert_same sentinel, cr.client_for_node(NODE)
  end

  def test_the_https_ladder_refuses_an_ipv4_identity
    cr, = build_cr(hosts: [{ computer_name: NODE, fqdn: '192.0.2.50' }],
                   url: 'https://vmm.example.com:5985/wsman')
    Fog::Compute.expects(:new).never

    error = assert_raises(ForemanHyperv::OperationRefused) { cr.client_for_node(NODE) }
    assert_includes error.message, 'hostname', 'an IPv4 identity refuses on certificate verification'
  end

  # ---- the storage-root derivation (D-P5-1) ------------------------------------

  def test_storage_roots_derive_the_canonical_csv_mounts_at_zero_extra_shells
    cr, control = build_cr

    roots = cr.bootdisk_storage_roots

    assert_equal [CSV_ROOT, 'C:\\ClusterStorage\\Volume2'], roots
    assert_empty control.calls, 'the roots ride the cached fabric — no control-plane call'
  end

  def test_a_failed_fabric_read_leaves_no_roots_and_fails_closed
    cr, = build_cr
    cr.stubs(:scvmm_fabric).raises(Fog::Hyperv::Errors::ServiceError.new('no answer'))

    assert_empty cr.bootdisk_storage_roots
  end

  def test_a_csv_name_the_canonical_form_cannot_carry_names_no_root
    cr, = build_cr(csvs: [{ cluster_name: 'cluster-a.example.com', name: 'Volume..1', capacity: 1,
                            free_space: 1 },
                          { cluster_name: 'cluster-a.example.com', name: 'Volume2', capacity: 1,
                            free_space: 1 }])

    assert_equal ['C:\\ClusterStorage\\Volume2'], cr.bootdisk_storage_roots
  end

  def test_the_storage_domain_id_is_the_derived_root_and_round_trips
    cr, = build_cr
    domains = cr.available_storage_domains('cluster-a.example.com')

    assert_equal %w[Volume1 Volume2], domains.map(&:name)
    assert_equal [CSV_ROOT, 'C:\\ClusterStorage\\Volume2'], domains.map(&:id)
    # The round-trip the form rides: a pick from the dropdown validates
    # against the roots the bootdisk seam answers.
    assert_equal domains.map(&:id), cr.bootdisk_storage_roots
  end

  # ---- the seam swap (ADR 0003 §7 decision 16): the fabric's reported paths ----

  # The measured fabric answers FULL PATHS (C:\ClusterStorage\Volume1/2/3):
  # a drive-rooted name rides as the root; a bare name keeps the canonical
  # construction — both shapes in one answer.
  def test_a_drive_rooted_csv_name_rides_as_the_root_and_a_bare_name_keeps_the_canonical_form
    cr, = build_cr(csvs: [{ cluster_name: 'cluster-a.example.com', name: 'C:\\ClusterStorage\\Volume1',
                            capacity: 1, free_space: 1 },
                          { cluster_name: 'cluster-a.example.com', name: 'Volume2',
                            capacity: 1, free_space: 1 }])

    assert_equal [CSV_ROOT, 'C:\\ClusterStorage\\Volume2'], cr.bootdisk_storage_roots
  end

  # A name the gate drops names itself in the log — the silence was the trap
  # (evidence 37 §7b: the path-shaped names dropped here answered roots=[]
  # all the way to the attach). The guards stay: empty, traversal, shape.
  def test_a_dropped_csv_root_names_itself_with_its_reason
    cr, = build_cr(csvs: [{ cluster_name: 'cluster-a.example.com', name: '', capacity: 1, free_space: 1 },
                          { cluster_name: 'cluster-a.example.com', name: 'Volume..1', capacity: 1, free_space: 1 },
                          { cluster_name: 'cluster-a.example.com', name: '\\\\fileserver\\share',
                            capacity: 1, free_space: 1 }])
    recorder = CsvDropRecorder.new
    cr.stubs(:logger).returns(recorder)

    assert_empty cr.bootdisk_storage_roots, 'a name that names no root names no root'
    assert_equal 3, recorder.warnings.size, 'every drop names itself — the silent drop was the trap'
    assert(recorder.warnings.all? { |w| w.include?('scvmm-cr') }, 'the warning names the resource')
    assert(recorder.warnings.any? { |w| w.include?('empty') }, 'the empty reason rides')
    assert(recorder.warnings.any? { |w| w.include?('traversal') }, 'the traversal reason rides')
    assert(recorder.warnings.any? { |w| w.include?('shape') }, 'the shape reason rides')
    assert(recorder.warnings.any? { |w| w.include?('fileserver') }, 'the dropped name itself rides')
  end

  # The ride's tag-dir scenario (decision 15's containment over the swapped
  # seam): the transfer lands the media in a tag dir UNDER the reported root
  # — the attach validation contains it and the ISO mounts where it landed
  # (the contained path answers its own spelling).
  def test_a_tag_dir_under_a_reported_path_root_passes_the_validation_and_mounts
    cr, control = build_cr(csvs: [{ cluster_name: 'cluster-a.example.com',
                                    name: 'C:\\ClusterStorage\\Volume1', capacity: 1, free_space: 1 }])
    machine = TestSupport::ScvmmBootdiskMachineDouble.new(UUID, control: control)
    node = build_ride(cr)
    cr.stubs(:find_real_vm_by_uuid).returns(machine)
    tag_dir = "#{CSV_ROOT}\\VirtualMachines\\sbx-acc-example"

    assert cr.iso_attach(ISO_NAME, UUID, storage_id: tag_dir)

    attach = node.calls.find { |call| call.first == :attach_vm_boot_dvd }
    assert_equal "#{tag_dir}\\#{ISO_NAME}", attach[2],
                 'the ISO mounts where the transfer landed it'
    assert_equal NODE, attach[4], 'the attach names the owning node'
  end

  # The domains arm rides the swap too: the fabric's CSVs are offered (the
  # silent drop had answered an empty list), and the round-trip holds — the
  # domain id IS a storage root.
  def test_a_drive_rooted_csv_names_a_storage_domain_and_the_round_trip_holds
    cr, = build_cr(csvs: [{ cluster_name: 'cluster-a.example.com',
                            name: 'C:\\ClusterStorage\\Volume1', capacity: 1, free_space: 1 }])
    domains = cr.available_storage_domains('cluster-a.example.com')

    assert_equal [CSV_ROOT], domains.map(&:id)
    assert_equal domains.map(&:id), cr.bootdisk_storage_roots
  end

  # ---- the placement: the machine's own reported Location ----------------------

  def test_the_blank_storage_id_rides_the_machines_location_parent
    cr, control = build_cr
    machine = TestSupport::ScvmmBootdiskMachineDouble.new(UUID, control: control)
    node = build_ride(cr)
    cr.stubs(:find_real_vm_by_uuid).returns(machine)

    assert cr.iso_attach(ISO_NAME, UUID)

    attach = node.calls.find { |call| call.first == :attach_vm_boot_dvd }
    assert_equal "#{CSV_ROOT}\\#{ISO_NAME}", attach[2], 'the ISO lands beside the machine config'
    assert_equal NODE, attach[4], 'the attach names the owning node'
    assert_equal 1, control.call_count(:refresh_scvmm_vm)
    assert_equal({ id: UUID }, control.last_kwargs(:refresh_scvmm_vm))
  end

  def test_an_explicit_storage_id_outside_the_derived_roots_refuses_before_the_wire
    cr, control = build_cr
    machine = TestSupport::ScvmmBootdiskMachineDouble.new(UUID, control: control)
    node = build_ride(cr)
    cr.stubs(:find_real_vm_by_uuid).returns(machine)

    assert_raises(ArgumentError) { cr.iso_attach(ISO_NAME, UUID, storage_id: 'D:\\Nope') }
    assert_empty node.calls, 'the refusal lands before any node call'
    assert_empty control.calls
  end

  def test_a_machine_without_a_drive_rooted_location_refuses_before_the_wire
    cr, control = build_cr
    machine = TestSupport::ScvmmBootdiskMachineDouble.new(UUID, control: control, path: 'web1')
    node = build_ride(cr)
    cr.stubs(:find_real_vm_by_uuid).returns(machine)

    error = assert_raises(ArgumentError) { cr.iso_attach(ISO_NAME, UUID) }
    assert_includes error.message, 'no usable storage root'
    assert_empty node.calls, 'the refusal lands before any node call'
  end

  def test_a_standalone_fabric_rides_the_location_parent_as_the_hosting_root
    cr, control = build_cr(csvs: [])
    machine = TestSupport::ScvmmBootdiskMachineDouble.new(UUID, control: control, path: 'D:\\VMs\\web1')
    node = build_ride(cr)
    cr.stubs(:find_real_vm_by_uuid).returns(machine)

    assert cr.iso_attach(ISO_NAME, UUID)
    attach = node.calls.find { |call| call.first == :attach_vm_boot_dvd }
    assert_equal "D:\\VMs\\#{ISO_NAME}", attach[2]
  end

  # ---- the refresh sync: attach mandatory, eject best-effort --------------------

  def test_a_failed_attach_refresh_raises_and_names_the_step
    cr, = build_cr(control: TestSupport::ScvmmBootdiskControlDouble.new(
      refresh_scvmm_vm: Fog::Hyperv::Errors::ServiceError.new('no answer')
    ))
    machine = TestSupport::ScvmmBootdiskMachineDouble.new(UUID, control: cr.client)
    node = build_ride(cr)
    cr.stubs(:find_real_vm_by_uuid).returns(machine)

    error = assert_raises(ForemanHyperv::OperationRefused) { cr.iso_attach(ISO_NAME, UUID) }
    assert_includes error.message, 're-read', 'the refusal names the sync step'
    assert_equal 1, node.call_count(:attach_vm_boot_dvd), 'the media was mounted before the sync failed'
  end

  def test_the_eject_refreshes_the_control_plane_best_effort
    cr, control = build_cr
    machine = TestSupport::ScvmmBootdiskMachineDouble.new(UUID, control: control)
    node = build_ride(cr)
    node.dvd_rows = { id: 'dvd-1', vm_id: UUID, path: "#{CSV_ROOT}\\#{ISO_NAME}" }
    cr.stubs(:find_real_vm_by_uuid).returns(machine)
    cr.iso_attach(ISO_NAME, UUID)
    control.calls.clear

    assert cr.iso_detach(UUID)

    assert_equal 1, node.call_count(:eject_vm_dvd_drive)
    assert_equal 1, control.call_count(:refresh_scvmm_vm)
    assert_equal({ id: UUID }, control.last_kwargs(:refresh_scvmm_vm))
  end

  def test_a_failed_eject_refresh_never_raises_and_the_build_proceeds
    cr, = build_cr(control: TestSupport::ScvmmBootdiskControlDouble.new(
      refresh_scvmm_vm: Fog::Hyperv::Errors::ServiceError.new('no answer')
    ))
    machine = TestSupport::ScvmmBootdiskMachineDouble.new(UUID, control: cr.client)
    node = build_ride(cr)
    node.dvd_rows = { id: 'dvd-1', vm_id: UUID, path: "#{CSV_ROOT}\\#{ISO_NAME}" }
    cr.stubs(:find_real_vm_by_uuid).returns(machine)
    # The attach's record: the eject's needle, as the attach leg leaves it.
    Rails.cache.write(ATTACH_KEY, "#{CSV_ROOT}\\#{ISO_NAME}", expires_in: 60)

    assert cr.iso_detach(UUID), '/unattended/built never blocks on the sync'
    assert_equal 1, node.call_count(:eject_vm_dvd_drive)
  end

  def test_the_no_media_eject_pays_no_sync_shell
    cr, control = build_cr
    machine = TestSupport::ScvmmBootdiskMachineDouble.new(UUID, control: control)
    node = build_ride(cr)
    cr.stubs(:find_real_vm_by_uuid).returns(machine)

    assert cr.iso_detach(UUID)
    assert_equal [:get_vm_dvd_drive], node.calls.map(&:first)
    assert_empty control.calls, 'no eject happened, so no sync rode'
  end

  # ---- the async ride: pull, attach, refresh, power via the control plane -------

  def stage_ticket(root: CSV_ROOT, bytes: 'ISO-PAYLOAD')
    iso = File.join(Dir.mktmpdir('bd-scvmm-iso'), ISO_NAME)
    File.binwrite(iso, bytes)
    staged = ForemanHyperv::BootdiskTransfer.stage(iso, machine: UUID)
    Rails.cache.write(TICKET_KEY, { vm_id: UUID, url: staged.url, nonce: staged.nonce,
                                    sha256: staged.sha256, bytes: staged.bytes,
                                    target: "#{root}\\#{ISO_NAME}", root: root, node: NODE },
                      expires_in: 60)
    staged
  end

  def test_the_async_ride_pulls_attaches_refreshes_and_powers_via_the_control_plane
    cr, control = build_cr
    machine = TestSupport::ScvmmBootdiskMachineDouble.new(UUID, control: control)
    node = build_ride(cr)
    cr.stubs(:find_real_vm_by_uuid).returns(machine)
    staged = stage_ticket
    Rails.cache.write(POWER_KEY, true, expires_in: 60)

    assert cr.bootdisk_finish_pull(TICKET_KEY)

    assert_equal 1, node.call_count(:fetch_url_to_path)
    fetch = node.calls.find { |call| call.first == :fetch_url_to_path }
    assert_equal staged.bytes, fetch[4], 'the pull answers the staged byte count'
    assert_equal NODE, fetch[5], 'the pull rides the owning node'
    assert_equal 1, node.call_count(:attach_vm_boot_dvd)
    # The boot-order posture pin: the control plane received the frozen
    # verbs and nothing else — the plugin composes no write of its own.
    assert_equal %i[refresh_scvmm_vm start_scvmm_vm], control.verb_names
    assert_equal({ id: UUID }, control.last_kwargs(:start_scvmm_vm))
    assert_equal 1, machine.starts
    assert_nil Rails.cache.read(TICKET_KEY), 'the claim retires once the media is mounted'
    assert_nil Rails.cache.read(POWER_KEY), 'the power mark is spent whatever the start does'
  end

  # The identity seam (ADR 0003 §7 decision 20): the ticket froze the
  # create-recorded SCVMM .Id, but by the pull the machine has materialized and
  # its current identity is the Hyper-V VMId. The attach must address the
  # resolved id (the direct-mode verbs take it); the claim retires under the
  # frozen id capture wrote it under.
  def test_the_pull_attaches_under_the_resolved_identity_and_retires_the_claim_under_the_frozen_one
    cr, control = build_cr
    machine = TestSupport::ScvmmBootdiskMachineDouble.new(UUID, control: control)
    node = build_ride(cr)
    cr.stubs(:find_real_vm_by_uuid).returns(machine)
    iso = File.join(Dir.mktmpdir('bd-scvmm-iso'), ISO_NAME)
    File.binwrite(iso, 'ISO-PAYLOAD')
    staged = ForemanHyperv::BootdiskTransfer.stage(iso, machine: SCVMM_ID)
    Rails.cache.write(STALE_TICKET_KEY, { vm_id: SCVMM_ID, url: staged.url, nonce: staged.nonce,
                                          sha256: staged.sha256, bytes: staged.bytes,
                                          target: "#{CSV_ROOT}\\#{ISO_NAME}", root: CSV_ROOT, node: NODE },
                      expires_in: 60)
    Rails.cache.write(STALE_POWER_KEY, true, expires_in: 60)
    Rails.cache.write(STALE_TASK_KEY, 'ep-stale', expires_in: 60)

    assert cr.bootdisk_finish_pull(STALE_TICKET_KEY)

    assert_equal 1, node.call_count(:attach_vm_boot_dvd)
    attach = node.calls.find { |call| call.first == :attach_vm_boot_dvd }
    assert_equal UUID, attach[1], 'the attach addresses the resolved identity, not the frozen ticket id'
    assert_equal({ id: UUID }, control.last_kwargs(:refresh_scvmm_vm))
    assert_equal({ id: UUID }, control.last_kwargs(:start_scvmm_vm))
    assert_equal 1, machine.starts, 'the deferred power-on rode once the media was mounted'
    assert_equal "#{CSV_ROOT}\\#{ISO_NAME}", Rails.cache.read(ATTACH_KEY),
                 'the attach path is recorded under the resolved id; the eject reads it under the host uuid'
    assert_nil Rails.cache.read(STALE_TICKET_KEY), 'the claim retires under the frozen id'
    assert_nil Rails.cache.read(STALE_POWER_KEY), 'the power mark is spent whatever the start does'
    assert_nil Rails.cache.read(STALE_TASK_KEY), 'the task id retires under the frozen id, not the resolved one'
  end

  def test_the_ride_dials_the_owning_node_never_the_endpoint
    cr, control = build_cr
    machine = TestSupport::ScvmmBootdiskMachineDouble.new(UUID, control: control, computer_name: NODE)
    node = build_ride(cr)
    cr.stubs(:find_real_vm_by_uuid).returns(machine)
    stage_ticket

    cr.bootdisk_finish_pull(TICKET_KEY)

    assert_equal 1, node.call_count(:fetch_url_to_path)
    assert_equal 1, node.call_count(:attach_vm_boot_dvd)
    assert_equal %i[refresh_scvmm_vm], control.verb_names,
                 'the endpoint client answers the sync only — never a data-plane verb'
  end

  def test_the_async_ride_honors_the_node_override
    cr, control = build_cr(overrides: "#{NODE} = node-override.example.com:5986")
    machine = TestSupport::ScvmmBootdiskMachineDouble.new(UUID, control: control)
    node = TestSupport::ScvmmBootdiskNodeDouble.new
    cr.stubs(:find_real_vm_by_uuid).returns(machine)
    # The real client_for_node composes the node client: the override's
    # endpoint, direct-mode options (no SCVMM key), at the override's port.
    Fog::Compute.expects(:new).once.with(
      node_client_options('http://node-override.example.com:5986/wsman')
    ).returns(node)
    stage_ticket
    Rails.cache.write(POWER_KEY, true, expires_in: 60)

    cr.bootdisk_finish_pull(TICKET_KEY)

    assert_equal 1, node.call_count(:fetch_url_to_path)
    assert_equal 1, node.call_count(:attach_vm_boot_dvd)
    assert_equal 1, control.call_count(:start_scvmm_vm)
  end

  def test_the_inline_attach_honors_the_node_override
    cr, control = build_cr(overrides: "#{NODE} = node-override.example.com")
    machine = TestSupport::ScvmmBootdiskMachineDouble.new(UUID, control: control)
    node = TestSupport::ScvmmBootdiskNodeDouble.new
    cr.stubs(:find_real_vm_by_uuid).returns(machine)
    Fog::Compute.expects(:new).once.with(
      node_client_options('http://node-override.example.com:5985/wsman')
    ).returns(node)

    assert cr.iso_attach(ISO_NAME, UUID)

    attach = node.calls.find { |call| call.first == :attach_vm_boot_dvd }
    assert_equal "#{CSV_ROOT}\\#{ISO_NAME}", attach[2]
    assert_equal 1, control.call_count(:refresh_scvmm_vm)
  end

  # ---- the handoff: the ticket names the derived root and the owning node ------

  def test_iso_upload_hands_the_ride_the_derived_root_and_the_owning_node
    Setting.stubs(:[]).with(:hyperv_bootdisk_async_pull_mb).returns(1)
    cr, control = build_cr
    machine = TestSupport::ScvmmBootdiskMachineDouble.new(UUID, control: control)
    node = build_ride(cr)
    cr.stubs(:find_real_vm_by_uuid).returns(machine)
    iso = File.join(Dir.mktmpdir('bd-scvmm-iso'), ISO_NAME)
    File.binwrite(iso, 'x' * 2_000_000)
    ForemanTasks.expects(:async_task).with do |klass, cr_id, key|
      klass == ForemanHyperv::BootdiskPull && cr_id == 7 && key == TICKET_KEY
    end.returns(stub(id: 'ep-1'))

    assert_equal 2_000_000, cr.iso_upload(iso, UUID)

    ticket = Rails.cache.read(TICKET_KEY)
    assert_equal CSV_ROOT, ticket[:root], 'the ticket names the derived root'
    assert_equal "#{CSV_ROOT}\\#{ISO_NAME}", ticket[:target]
    assert_equal NODE, ticket[:node]
    assert_empty node.calls, 'the multi-minute pull lives in the task, not in the build queue'
  end

  # ---- the SCVMM ride gate: the bounded wait for the async create ---------------
  #
  # fog's create answers immediately and the machine materializes when the create
  # job lands, so the ISO step can meet a machine that is not there yet or still
  # UnderCreation (a state VM_STATE_MAP does not name). The gate waits, bounded.

  def test_the_scvmm_ride_gate_proceeds_when_the_machine_is_already_off
    cr, control = build_cr
    machine = TestSupport::ScvmmBootdiskMachineDouble.new(UUID, control: control, state: :Off)
    cr.stubs(:find_real_vm_by_uuid).returns(machine)
    cr.stubs(:sleep)

    assert_equal machine, cr.bootdisk_ride_check!(UUID)
  end

  def test_the_scvmm_ride_gate_waits_for_the_machine_to_settle_before_riding
    cr, control = build_cr
    machine = TestSupport::ScvmmBootdiskMachineDouble.new(UUID, control: control, state: :Off)
    # Two reads answer nothing (the create job has not landed the machine), the
    # third answers Off — the gate polls through the wait instead of refusing.
    cr.stubs(:find_real_vm_by_uuid).returns(nil, nil, machine)
    cr.stubs(:sleep)

    assert_equal machine, cr.bootdisk_ride_check!(UUID)
  end

  def test_the_scvmm_ride_gate_refuses_a_machine_that_is_not_off
    cr, control = build_cr
    machine = TestSupport::ScvmmBootdiskMachineDouble.new(UUID, control: control, state: :Running)
    cr.stubs(:find_real_vm_by_uuid).returns(machine)

    err = assert_raises(ForemanHyperv::OperationRefused) { cr.bootdisk_ride_check!(UUID) }
    assert_match(/cannot be attached while the machine/, err.message)
  end

  def test_the_scvmm_ride_gate_refuses_honestly_when_the_create_never_settles
    cr, = build_cr
    cr.stubs(:find_real_vm_by_uuid).returns(nil)
    cr.stubs(:sleep)
    t0 = Time.now.utc
    Time.stubs(:now).returns(t0, t0 + 200, t0 + 400, t0 + 600, t0 + 800, t0 + 1000)

    err = assert_raises(ForemanHyperv::OperationRefused) { cr.bootdisk_ride_check!(UUID) }
    assert_match(/waited for the machine to settle/, err.message)
  end

  # ---- direct mode never takes an SCVMM arm ------------------------------------

  def test_a_direct_resource_refuses_at_the_ride_gate_without_waiting
    cr = ForemanHyperv::Hyperv.new(name: 'direct-cr', url: CR_URL, user: 'u', password: 'p')
    cr.stubs(:find_real_vm_by_uuid).returns(nil)

    err = assert_raises(ForemanHyperv::OperationRefused) { cr.bootdisk_ride_check!(UUID) }
    assert_match(/no virtual machine/, err.message)
  end

  def test_a_direct_resource_answers_its_own_storage_roots
    cr = ForemanHyperv::Hyperv.new(name: 'direct-cr', url: CR_URL, user: 'u', password: 'p')
    host = Struct.new(:virtual_machine_path, :virtual_hard_disk_path)
                 .new('C:\\VMs', 'C:\\Disks')
    cr.stubs(:hypervisor).returns(host)
    cr.stubs(:clusters).returns([])

    assert_equal ['C:\\VMs', 'C:\\Disks'], cr.bootdisk_storage_roots
  end
end
