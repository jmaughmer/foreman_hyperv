# frozen_string_literal: true

require 'test_helper'
require 'active_support/test_case'
require 'tmpdir'
require 'fileutils'
require_relative '../support/scvmm_bootdisk_double'
require_relative '../support/fake_cache_store'
require_relative '../support/ride_claims'

# The SCVMM hybrid bootdisk: the control plane owns the model, the owning
# Hyper-V node owns the data plane. Every SCVMM arm answers super in direct
# mode (the existing node-addressing and bootdisk suites ARE the direct gate
# this file leans on); this file pins the SCVMM arms — the node addressing
# (overrides first, then the fabric-reported identity, the TLS refusal
# ladder kept whole), the storage-root derivation (canonical CSV
# mounts from the cached fabric at 0 extra shells; the machine's own
# reported Location parent as the per-machine hosting evidence), the handoff
# (stage + freeze + dispatch — the request never resolves the machine's
# world), the finish-marker gate (the pull waits on the job wait's marker,
# never races it), the identity alias (the reconciled VMId finds the frozen
# claim), the refresh sync (attach mandatory, eject best-effort), and the
# ride power-on via the control plane's start verb, gated on the build
# still being wanted. No SCVMM server exists until the e2e battery, so the
# whole surface is mock/contract-proven.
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
  include TestSupport::RideClaims

  alias assert_not refute

  UUID = '1c51c4ee-df90-4cee-a9f7-218888711248'
  CR_URL = 'http://vmm.example.com:5985/wsman'
  NODE = 'node-a1'
  NODE_FQDN = 'node-a1.example.com'
  CSV_ROOT = 'C:\\ClusterStorage\\Volume1'
  ISO_NAME = 'host.example.com.iso'

  # Scoped by the id every build_cr answers with.
  TICKET_KEY = "foreman_hyperv/bootdisk_pull/7/#{UUID}".freeze
  ATTACH_KEY = "foreman_hyperv/bootdisk_attach/7/#{UUID}".freeze

  # The identity seam: the BootdiskPull ticket froze
  # the create-recorded SCVMM .Id (SCVMM_ID) while the machine's current
  # identity is the Hyper-V VMId (UUID). The pull attaches under the resolved
  # id; the claim retires under the frozen one.
  SCVMM_ID = '2b7d9e01-4c6a-4f88-9d21-0a5c3e7f6b42'

  # The finish marker the job wait writes: the pull's gate. String keys —
  # the marker survives every cache store's serializer that way.
  READY_MARKER = { 'state' => 'ready', 'vm_id' => UUID }.freeze
  # The reconciled-identity alias: the ticket's key for a machine id.
  ALIAS_KEY = "foreman_hyperv/bootdisk_alias/7/#{UUID.downcase}".freeze

  def setup
    @previous_cache = Rails.cache
    Rails.cache = TestSupport::FakeCacheStore.new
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
    # The thumbprint key answers blank (the shipped default): the catch-all
    # would hand the pin gate a string that is not a SHA-256 thumbprint, and
    # every pull in the suite would refuse.
    Setting.stubs(:[]).with(:hyperv_bootdisk_pull_ca_thumbprint).returns('')
    # The allow-HTTP key answers true (the shipped default) for the same
    # reason: the catch-all would hand the fail-closed boolean gate a URL
    # string, and every pull in the suite would refuse.
    Setting.stubs(:[]).with(:hyperv_bootdisk_allow_http_pull).returns(true)
    ForemanHyperv::BootdiskTransfer.stubs(:pull_url_reachable?).returns(true)
  end

  teardown do
    ForemanHyperv::BootdiskTransfer.served_root = nil
    ForemanHyperv::BootdiskTransfer.staging_root = nil
    FileUtils.remove_entry(@served) if @served && File.directory?(@served)
    FileUtils.remove_entry(@staging) if @staging && File.directory?(@staging)
    Rails.cache = @previous_cache if @previous_cache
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
    # The finish marker gates every SCVMM ride (attach, finish-pull): ready by
    # default — the tests that pin marker variation re-stub it (the latest
    # mocha stub wins).
    cr.scvmm_job_completion.stubs(:read_ready).returns(READY_MARKER)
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

  # ---- the node addressing: overrides first, then the fabric ----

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

  # ---- the storage-root derivation ------------------------------------

  def test_storage_roots_derive_the_canonical_csv_mounts_at_zero_extra_shells
    cr, control = build_cr

    roots = cr.send(:storage_roots)

    assert_equal [CSV_ROOT, 'C:\\ClusterStorage\\Volume2'], roots
    assert_empty control.calls, 'the roots ride the cached fabric — no control-plane call'
  end

  def test_a_failed_fabric_read_leaves_no_roots_and_fails_closed
    cr, = build_cr
    cr.stubs(:scvmm_fabric).raises(Fog::Hyperv::Errors::ServiceError.new('no answer'))

    assert_empty cr.send(:storage_roots)
  end

  def test_a_csv_name_the_canonical_form_cannot_carry_names_no_root
    cr, = build_cr(csvs: [{ cluster_name: 'cluster-a.example.com', name: 'Volume..1', capacity: 1,
                            free_space: 1 },
                          { cluster_name: 'cluster-a.example.com', name: 'Volume2', capacity: 1,
                            free_space: 1 }])

    assert_equal ['C:\\ClusterStorage\\Volume2'], cr.send(:storage_roots)
  end

  def test_the_storage_domain_id_is_the_derived_root_and_round_trips
    cr, = build_cr
    domains = cr.available_storage_domains('cluster-a.example.com')

    assert_equal %w[Volume1 Volume2], domains.map(&:name)
    assert_equal [CSV_ROOT, 'C:\\ClusterStorage\\Volume2'], domains.map(&:id)
    # The round-trip the form rides: a pick from the dropdown validates
    # against the roots the bootdisk seam answers.
    assert_equal domains.map(&:id), cr.send(:storage_roots)
  end

  # ---- the seam swap: the fabric's reported paths ----

  # The measured fabric answers FULL PATHS (C:\ClusterStorage\Volume1/2/3):
  # a drive-rooted name rides as the root; a bare name keeps the canonical
  # construction — both shapes in one answer.
  def test_a_drive_rooted_csv_name_rides_as_the_root_and_a_bare_name_keeps_the_canonical_form
    cr, = build_cr(csvs: [{ cluster_name: 'cluster-a.example.com', name: 'C:\\ClusterStorage\\Volume1',
                            capacity: 1, free_space: 1 },
                          { cluster_name: 'cluster-a.example.com', name: 'Volume2',
                            capacity: 1, free_space: 1 }])

    assert_equal [CSV_ROOT, 'C:\\ClusterStorage\\Volume2'], cr.send(:storage_roots)
  end

  # A name the gate drops names itself in the log — the silence was the trap
  # (the path-shaped names dropped here answered roots=[]
  # all the way to the attach). The guards stay: empty, traversal, shape.
  def test_a_dropped_csv_root_names_itself_with_its_reason
    cr, = build_cr(csvs: [{ cluster_name: 'cluster-a.example.com', name: '', capacity: 1, free_space: 1 },
                          { cluster_name: 'cluster-a.example.com', name: 'Volume..1', capacity: 1, free_space: 1 },
                          { cluster_name: 'cluster-a.example.com', name: '\\\\fileserver\\share',
                            capacity: 1, free_space: 1 }])
    recorder = CsvDropRecorder.new
    cr.stubs(:logger).returns(recorder)

    assert_empty cr.send(:storage_roots), 'a name that names no root names no root'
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
    assert_equal domains.map(&:id), cr.send(:storage_roots)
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

  def test_a_machine_with_a_traversal_in_its_location_refuses_before_the_wire
    cr, control = build_cr
    machine = TestSupport::ScvmmBootdiskMachineDouble.new(
      UUID, control: control, path: 'C:\\ClusterStorage\\Volume1\\..\\..\\Windows\\System32\\web1'
    )
    node = build_ride(cr)
    cr.stubs(:find_real_vm_by_uuid).returns(machine)

    error = assert_raises(ArgumentError) { cr.iso_attach(ISO_NAME, UUID) }
    assert_includes error.message, 'no usable storage root'
    assert_empty node.calls, 'the refusal lands before any node call'
  end

  def test_a_machine_with_a_forward_slash_in_its_location_refuses_before_the_wire
    cr, control = build_cr
    machine = TestSupport::ScvmmBootdiskMachineDouble.new(
      UUID, control: control, path: 'C:/ClusterStorage/Volume1/web1'
    )
    node = build_ride(cr)
    cr.stubs(:find_real_vm_by_uuid).returns(machine)

    error = assert_raises(ArgumentError) { cr.iso_attach(ISO_NAME, UUID) }
    assert_includes error.message, 'no usable storage root'
    assert_empty node.calls
  end

  def test_a_machine_with_control_characters_in_its_location_refuses_before_the_wire
    cr, control = build_cr
    machine = TestSupport::ScvmmBootdiskMachineDouble.new(
      UUID, control: control, path: "C:\\ClusterStorage\\Volume1\n\\web1"
    )
    node = build_ride(cr)
    cr.stubs(:find_real_vm_by_uuid).returns(machine)

    error = assert_raises(ArgumentError) { cr.iso_attach(ISO_NAME, UUID) }
    assert_includes error.message, 'no usable storage root'
    assert_empty node.calls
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

  # The handoff's frozen shape: the create-time identity, the staged bytes,
  # and NOTHING resolved — the pull derives the placement (root/target/node)
  # after the marker says the machine exists.
  def stage_ticket(vm_id: UUID, deadline_at: nil, job_id: nil, **ride)
    iso = File.join(Dir.mktmpdir('bd-scvmm-iso'), ISO_NAME)
    File.binwrite(iso, 'ISO-PAYLOAD')
    staged = ForemanHyperv::BootdiskTransfer.stage(iso)
    attributes = { scvmm_id: vm_id, iso_filename: ISO_NAME, url: staged.url, nonce: staged.nonce,
                   sha256: staged.sha256, bytes: staged.bytes, deadline_at: deadline_at, job_id: job_id }.compact
    @claim = seed_ride(vm_id, attributes, **ride)
    staged
  end

  def test_the_async_ride_pulls_attaches_refreshes_and_powers_via_the_control_plane
    cr, control = build_cr
    machine = TestSupport::ScvmmBootdiskMachineDouble.new(UUID, control: control)
    node = build_ride(cr)
    cr.stubs(:find_real_vm_by_uuid).returns(machine)
    staged = stage_ticket(power: true)

    assert finish_ride(cr, @claim)

    assert_equal 1, node.call_count(:fetch_url_to_path)
    fetch = node.calls.find { |call| call.first == :fetch_url_to_path }
    assert_equal staged.bytes, fetch[4], 'the pull answers the staged byte count'
    assert_equal NODE, fetch[5], 'the pull rides the owning node'
    attach = node.calls.find { |call| call.first == :attach_vm_boot_dvd }
    assert_equal 1, node.call_count(:attach_vm_boot_dvd)
    assert_equal "#{CSV_ROOT}\\#{ISO_NAME}", attach[2],
                 'the pull resolved the placement the machine\'s reported Location vouches for'
    # The boot-order posture pin: the control plane received the frozen
    # verbs and nothing else — the plugin composes no write of its own.
    assert_equal %i[refresh_scvmm_vm start_scvmm_vm], control.verb_names
    assert_equal({ id: UUID }, control.last_kwargs(:start_scvmm_vm))
    assert_equal 1, machine.starts
    assert_nil ride_record(:ticket, UUID), 'the claim retires once the media is mounted'
    assert_nil ride_record(:power, UUID), 'the power mark is spent whatever the start does'
  end

  # The identity seam: the ticket froze the
  # create-recorded SCVMM .Id, but by the pull the machine has materialized and
  # its current identity is the Hyper-V VMId. The attach must address the
  # resolved id (the direct-mode verbs take it); the claim retires under the
  # frozen id capture wrote it under.
  def test_the_pull_attaches_under_the_resolved_identity_and_retires_the_claim_under_the_frozen_one
    cr, control = build_cr
    machine = TestSupport::ScvmmBootdiskMachineDouble.new(UUID, control: control)
    node = build_ride(cr)
    cr.stubs(:find_real_vm_by_uuid).returns(machine)
    stage_ticket(vm_id: SCVMM_ID, power: true, task_id: 'ep-stale')
    cr.expects(:invalidate_power_window).once

    assert finish_ride(cr, @claim)

    assert_equal 1, node.call_count(:attach_vm_boot_dvd)
    attach = node.calls.find { |call| call.first == :attach_vm_boot_dvd }
    assert_equal UUID, attach[1], 'the attach addresses the resolved identity, not the frozen ticket id'
    assert_equal({ id: UUID }, control.last_kwargs(:refresh_scvmm_vm))
    assert_equal({ id: UUID }, control.last_kwargs(:start_scvmm_vm))
    assert_equal 1, machine.starts, 'the deferred power-on rode once the media was mounted'
    assert_equal "#{CSV_ROOT}\\#{ISO_NAME}", cr.bootdisk_ride.read_attach_path(UUID),
                 'the attach path is recorded under the resolved id; the eject reads it under the host uuid'
    assert_equal SCVMM_ID.downcase, Rails.cache.read(ALIAS_KEY),
                 'the reconciled identity aliases the frozen one for every later lookup'
    assert_nil ride_record(:ticket, SCVMM_ID), 'the claim retires under the frozen id'
    assert_nil ride_record(:power, SCVMM_ID), 'the power mark is spent whatever the start does'
    assert_nil ride_record(:task, SCVMM_ID), 'the task id retires under the frozen id, not the resolved one'
  end

  # A rebuild ticket names the host uuid under both identities, but the
  # finish marker still rides the create-time identity the job wait wrote
  # under. The alias written at materialization bridges them; without it
  # the pull waits out the whole settle ceiling on a marker it never reads.
  def test_the_rebuild_pull_waits_on_the_marker_under_the_aliased_create_id
    cr, control = build_cr
    machine = TestSupport::ScvmmBootdiskMachineDouble.new(UUID, control: control)
    node = build_ride(cr)
    cr.stubs(:find_real_vm_by_uuid).returns(machine)
    cr.scvmm_job_completion.stubs(:read_ready).with(SCVMM_ID).returns(READY_MARKER)
    # A read under the host uuid would poll the whole settle ceiling on a
    # marker that never comes: fail at once, naming the wrong identity.
    cr.scvmm_job_completion.stubs(:read_ready).with(UUID).raises('the marker rides the create-time identity')
    Rails.cache.write(ALIAS_KEY, SCVMM_ID.downcase, expires_in: 60)
    stage_ticket(power: true)

    assert finish_ride(cr, @claim)

    assert_equal 1, node.call_count(:fetch_url_to_path), 'the pull ran once the aliased marker answered ready'
    assert_equal 1, machine.starts
    assert_equal SCVMM_ID.downcase, Rails.cache.read(ALIAS_KEY),
                 'the alias is a durable identity fact: the claim release keeps it for the next rebuild'
  end

  def test_the_ride_dials_the_owning_node_never_the_endpoint
    cr, control = build_cr
    machine = TestSupport::ScvmmBootdiskMachineDouble.new(UUID, control: control, computer_name: NODE)
    node = build_ride(cr)
    cr.stubs(:find_real_vm_by_uuid).returns(machine)
    stage_ticket

    finish_ride(cr, @claim)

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
    stage_ticket(power: true)

    finish_ride(cr, @claim)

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

  # ---- the handoff: stage, freeze, dispatch — the request never waits -------------

  def test_iso_upload_hands_off_without_resolving_the_machines_world
    cr, control = build_cr
    node = build_ride(cr)
    iso = File.join(Dir.mktmpdir('bd-scvmm-iso'), ISO_NAME)
    File.binwrite(iso, 'x' * 2_000_000)
    ForemanTasks.expects(:async_task).with do |klass, cr_id, key|
      klass == ForemanHyperv::BootdiskPull && cr_id == 7 && key == TICKET_KEY
    end.returns(stub(id: 'ep-1'))

    assert_equal 2_000_000, cr.iso_upload(iso, UUID)

    ticket = ride_record(:ticket, UUID)
    assert_equal UUID, ticket[:vm_id], 'the claim freezes the create-time identity'
    assert_equal UUID, ticket[:scvmm_id]
    assert_equal ISO_NAME, ticket[:iso_filename], 'the pull re-derives the target from the filename'
    assert_equal 2_000_000, ticket[:bytes]
    assert_nil ticket[:root], 'the placement resolves in the pull, where the machine exists'
    assert_nil ticket[:target]
    assert_nil ticket[:node]
    assert_equal 'ep-1', ride_record(:task, UUID), 'the task id rides the claim'
    assert Dir.children(@staging).none? { |name| name.end_with?('.json') },
           'the handoff does not write the removed JSON receipt'
    assert_empty node.calls, 'no data-plane call rides the handoff'
    assert_empty control.calls, 'no control-plane call rides the handoff either'
  end

  def test_iso_upload_freezes_the_chosen_storage_id_for_the_pull_to_resolve
    cr, = build_cr
    iso = File.join(Dir.mktmpdir('bd-scvmm-iso'), ISO_NAME)
    File.binwrite(iso, 'payload')
    ForemanTasks.stubs(:async_task).returns(stub(id: 'ep-2'))

    cr.iso_upload(iso, UUID, storage_id: CSV_ROOT)

    ticket = ride_record(:ticket, UUID)
    assert_equal CSV_ROOT, ticket[:storage_id], 'the pull lands the bytes where the operator chose'
  end

  def test_iso_upload_carries_the_explicit_create_job_identity
    cr, = build_cr
    iso = File.join(Dir.mktmpdir('bd-scvmm-iso'), ISO_NAME)
    File.binwrite(iso, 'payload')
    ForemanTasks.stubs(:async_task).returns(stub(id: 'ep-job'))

    cr.iso_upload(iso, UUID, job_id: 'job-create')

    assert_equal 'job-create', ride_record(:ticket, UUID)[:job_id]
  end

  def test_a_handoff_whose_task_cannot_start_refuses_and_discards_the_staged_image
    cr, = build_cr
    iso = File.join(Dir.mktmpdir('bd-scvmm-iso'), ISO_NAME)
    File.binwrite(iso, 'payload')
    ForemanTasks.stubs(:async_task).raises(RuntimeError, 'the queue is down')
    ForemanHyperv::BootdiskTransfer.expects(:discard).with { |nonce| nonce.is_a?(String) }

    err = assert_raises(ForemanHyperv::OperationRefused) { cr.iso_upload(iso, UUID) }

    assert_match(/transfer task could not start/, err.message)
    assert_nil ride_record(:ticket, UUID), 'the claim goes with the discard'
  end

  # ---- the SCVMM ride gate: the finish marker gates the pull -----------------------
  #
  # fog's create answers immediately and the machine materializes when the
  # create job lands, so the task waits for the job wait's finish marker. The
  # gate itself makes one check and never waits: ready proceeds, failed aborts
  # with the job's own detail, and anything else refuses.

  def test_the_scvmm_ride_gate_proceeds_when_the_marker_says_ready_and_the_machine_is_off
    cr, control = build_cr
    machine = TestSupport::ScvmmBootdiskMachineDouble.new(UUID, control: control, state: :Off)
    cr.stubs(:find_real_vm_by_uuid).returns(machine)

    assert_equal machine, cr.bootdisk_ride_check!(UUID)
  end

  # SCVMM reports the machine off as soon as its job ends, before the job wait has set the MAC
  # addresses, the cloud and the TPM.
  def test_the_scvmm_ride_gate_refuses_a_machine_that_is_off_but_not_finished
    cr, control = build_cr
    node = build_ride(cr)
    machine = TestSupport::ScvmmBootdiskMachineDouble.new(UUID, control: control, state: :Off)
    cr.stubs(:find_real_vm_by_uuid).returns(machine)
    cr.scvmm_job_completion.stubs(:read_ready).returns(pending_marker(600))
    cr.expects(:sleep).never

    [-> { cr.bootdisk_ride_check!(UUID) }, -> { cr.iso_attach(ISO_NAME, UUID) }].each do |step|
      error = assert_raises(ForemanHyperv::OperationRefused, &step)
      assert_match(/SCVMM has not finished the machine/, error.message)
    end
    assert_empty node.calls
  end

  # The marker is one hour's fact: a rebuild after it expired (or under an
  # id it never rode) still proceeds — a machine already materialized and
  # off is finished by its own answer.
  def test_the_scvmm_ride_gate_proceeds_when_the_marker_is_gone_but_the_machine_is_off
    cr, control = build_cr
    machine = TestSupport::ScvmmBootdiskMachineDouble.new(UUID, control: control, state: :Off)
    cr.stubs(:find_real_vm_by_uuid).returns(machine)
    cr.scvmm_job_completion.stubs(:read_ready).returns(nil)

    assert_equal machine, cr.bootdisk_ride_check!(UUID)
  end

  def test_the_scvmm_ride_gate_refuses_an_off_machine_without_a_job_marker
    cr, control = build_cr
    machine = TestSupport::ScvmmBootdiskMachineDouble.new(UUID, control: control, state: :Off)
    cr.stubs(:find_real_vm_by_uuid).returns(machine)
    cr.scvmm_job_completion.stubs(:read_ready).returns(nil)

    error = assert_raises(ForemanHyperv::OperationRefused) do
      cr.bootdisk_ride_check!(UUID, job_id: 'job-1')
    end
    assert_match(/SCVMM has not finished the machine/, error.message)
  end

  def test_the_scvmm_ride_gate_aborts_at_once_on_a_failed_marker
    cr, = build_cr
    cr.stubs(:find_real_vm_by_uuid).returns(nil)
    cr.scvmm_job_completion.stubs(:read_ready).returns({ 'state' => 'failed', 'error' => 'The operation was canceled' })

    err = assert_raises(ForemanHyperv::OperationRefused) { cr.bootdisk_ride_check!(UUID) }
    assert_match(/ended without a finished machine/, err.message)
    assert_includes err.message, 'The operation was canceled', 'the job\'s own detail rides the refusal'
  end

  def test_the_scvmm_ride_gate_refuses_a_machine_that_is_not_off
    cr, control = build_cr
    machine = TestSupport::ScvmmBootdiskMachineDouble.new(UUID, control: control, state: :Running)
    cr.stubs(:find_real_vm_by_uuid).returns(machine)

    err = assert_raises(ForemanHyperv::OperationRefused) { cr.bootdisk_ride_check!(UUID) }
    assert_match(/cannot be attached while the machine/, err.message)
  end

  def test_the_scvmm_ride_gate_refuses_a_machine_whose_state_the_map_does_not_name
    cr, control = build_cr
    machine = TestSupport::ScvmmBootdiskMachineDouble.new(UUID, control: control, state: nil)
    cr.stubs(:find_real_vm_by_uuid).returns(machine)

    err = assert_raises(ForemanHyperv::OperationRefused) { cr.bootdisk_ride_check!(UUID) }
    assert_match(/SCVMM has not finished the machine/, err.message)
  end

  # The machine's raw status decides — the states the control plane
  # reports for a machine that never materialized or is gone fail the ride at
  # once, naming the status, instead of riding the settle ceiling.
  def test_the_scvmm_ride_gate_fails_fast_on_the_statuses_that_carry_a_build
    %w[CreationFailed Missing Unsupported].each do |status|
      cr, control = build_cr
      machine = TestSupport::ScvmmBootdiskMachineDouble.new(UUID, control: control, state: nil,
                                                                  scvmm_status: status)
      cr.stubs(:find_real_vm_by_uuid).returns(machine)

      err = assert_raises(ForemanHyperv::OperationRefused) { cr.bootdisk_ride_check!(UUID) }
      assert_match(/cannot carry a build/, err.message)
      assert_includes err.message, status
    end
  end

  def test_the_scvmm_ride_gate_refuses_without_a_marker_and_a_machine
    cr, = build_cr
    cr.stubs(:find_real_vm_by_uuid).returns(nil)
    cr.scvmm_job_completion.stubs(:read_ready).returns(nil)
    cr.expects(:sleep).never

    err = assert_raises(ForemanHyperv::OperationRefused) { cr.bootdisk_ride_check!(UUID) }
    assert_match(/SCVMM has not finished the machine/, err.message)
  end

  def test_the_scvmm_ride_gate_reuses_the_probed_server_without_a_second_lookup
    cr, control = build_cr
    machine = TestSupport::ScvmmBootdiskMachineDouble.new(UUID, control: control, state: :Off)
    cr.scvmm_job_completion.stubs(:read_ready).returns(nil)
    cr.expects(:scvmm_bootdisk_probe_machine).once.returns(machine)

    assert_equal machine, cr.bootdisk_ride_check!(UUID)
  end

  def test_the_scvmm_ride_gate_refuses_when_the_machine_is_gone_after_ready
    cr, = build_cr
    cr.stubs(:find_real_vm_by_uuid).returns(nil)

    err = assert_raises(ForemanHyperv::OperationRefused) { cr.bootdisk_ride_check!(UUID) }
    assert_match(/no virtual machine/, err.message)
  end

  # ---- the wait of the transfer task: one look at a time ----------------------------

  def pending_marker(seconds_left)
    { 'state' => 'pending', 'job_id' => 'job-1', 'deadline_at' => Time.now.to_i + seconds_left }
  end

  def wait_state(cr, last = nil)
    cr.bootdisk_wait_state(cr.bootdisk_ride.ticket_key(@claim.claim_id), @claim.token, last)
  end

  # A resource with a staged transfer and one machine; the marker is what the job wait has written.
  def waiting_cr(marker, state: :Off, status: 'PowerOff', **ride)
    cr, control = build_cr
    build_ride(cr)
    machine = TestSupport::ScvmmBootdiskMachineDouble.new(UUID, control: control, state: state, scvmm_status: status)
    cr.stubs(:find_real_vm_by_uuid).returns(machine)
    cr.scvmm_job_completion.stubs(:read_ready).returns(marker)
    cr.expects(:sleep).never
    stage_ticket(**ride)
    cr
  end

  def test_the_handoff_freezes_the_pending_job_identity_and_deadline_in_the_ticket
    cr, = build_cr
    deadline = Time.now.to_i + 600
    cr.scvmm_job_completion.stubs(:marker_snapshot).with(UUID).returns(
      { 'state' => 'pending', 'job_id' => 'job-new', 'deadline_at' => deadline }
    )
    staged = stub(url: 'https://foreman.test/iso', nonce: 'nonce', sha256: 'sha', bytes: 1)

    payload = cr.bootdisk_scvmm_ticket_payload(ISO_NAME, UUID, staged, nil)

    assert_equal deadline, payload[:deadline_at]
    assert_equal 'job-new', payload[:job_id]
  end

  def test_the_handoff_uses_the_explicit_create_job_identity
    cr, = build_cr
    cr.scvmm_job_completion.stubs(:marker_snapshot).with(UUID).returns(
      { 'state' => 'pending', 'job_id' => 'job-old', 'deadline_at' => Time.now.to_i + 60 }
    )
    staged = stub(url: 'https://foreman.test/iso', nonce: 'nonce', sha256: 'sha', bytes: 1)

    payload = cr.bootdisk_scvmm_ticket_payload(ISO_NAME, UUID, staged, nil, job_id: 'job-create')

    assert_equal 'job-create', payload[:job_id]
    assert_nil payload[:deadline_at], 'another job cannot supply this create\'s deadline'
  end

  def test_the_handoff_captures_a_terminal_identity_for_a_fast_result
    cr, = build_cr
    cr.scvmm_job_completion.stubs(:marker_snapshot).with(UUID).returns(
      { 'state' => 'failed', 'job_id' => 'job-fast', 'error' => 'failed' }
    )
    staged = stub(url: 'https://foreman.test/iso', nonce: 'nonce', sha256: 'sha', bytes: 1)

    payload = cr.bootdisk_scvmm_ticket_payload(ISO_NAME, UUID, staged, nil)

    assert_equal 'job-fast', payload[:job_id]
    assert_nil payload[:deadline_at]
  end

  def test_the_wait_goes_on_while_the_marker_is_pending_though_the_machine_is_off
    freeze_time do
      cr = waiting_cr(pending_marker(600))

      assert_equal({ 'state' => 'waiting', 'job_id' => 'job-1', 'deadline_at' => Time.now.to_i + 600,
                     'probed_at' => Time.now.to_i }, wait_state(cr))
      cr.scvmm_job_completion.stubs(:read_ready).returns(READY_MARKER)
      assert_equal({ 'state' => 'ended' }, wait_state(cr))
    end
  end

  # A task that starts late has the deadline of the job, not one of its own.
  def test_the_wait_ends_at_the_deadline_of_the_job_plus_the_slack
    freeze_time do
      slack = ForemanHyperv::ScvmmBootdisk::SCVMM_FINISH_WAIT_SLACK

      assert_equal 'waiting', wait_state(waiting_cr(pending_marker(1 - slack)))['state']
      assert_equal 'ended', wait_state(waiting_cr(pending_marker(-slack)))['state']
    end
  end

  def test_the_wait_without_a_marker_goes_by_the_machine_and_keeps_its_first_deadline
    freeze_time do
      assert_equal 'ended', wait_state(waiting_cr(nil))['state'], 'a rebuild has no marker'

      cr = waiting_cr(nil, state: :Running, status: 'Running')
      first = wait_state(cr)
      assert_equal Time.now.to_i + cr.effective_scvmm_job_timeout, first['deadline_at']
      travel 60.seconds
      assert_equal first['deadline_at'], wait_state(cr, first)['deadline_at']
      travel_to Time.zone.at(first['deadline_at'] + ForemanHyperv::ScvmmBootdisk::SCVMM_FINISH_WAIT_SLACK)
      assert_equal 'ended', wait_state(cr, first)['state']
    end
  end

  def test_the_wait_does_not_use_off_fallback_when_the_job_marker_is_absent
    freeze_time do
      cr = waiting_cr(nil, job_id: 'job-1')

      assert_equal 'waiting', wait_state(cr)['state']
    end
  end

  def test_a_finished_marker_is_terminal_without_accepting_the_off_fallback
    freeze_time do
      finished = { 'state' => 'finished', 'job_id' => 'job-1', 'vm_id' => UUID }
      cr = waiting_cr(finished, job_id: 'job-1')

      assert_equal 'ended', wait_state(cr)['state']
      assert_raises(ForemanHyperv::OperationRefused) do
        cr.bootdisk_ride_check!(UUID, job_id: 'job-1')
      end
    end
  end

  def test_the_wait_uses_the_ticket_deadline_after_the_marker_expires
    freeze_time do
      deadline = Time.now.to_i - ForemanHyperv::ScvmmBootdisk::SCVMM_FINISH_WAIT_SLACK
      cr = waiting_cr(nil, state: :Running, status: 'Running', deadline_at: deadline)

      assert_equal 'ended', wait_state(cr)['state'],
                   'an expired marker cannot start a fresh full timeout'
    end
  end

  def test_the_wait_keeps_the_original_deadline_after_the_marker_disappears
    freeze_time do
      cr = waiting_cr(pending_marker(600), state: :Running, status: 'Running')
      first = wait_state(cr)
      cr.scvmm_job_completion.stubs(:read_ready).returns(nil)

      assert_equal first['deadline_at'], wait_state(cr, first)['deadline_at']
    end
  end

  def test_the_wait_ignores_a_failed_marker_from_an_older_job
    freeze_time do
      old_failure = { 'state' => 'failed', 'job_id' => 'job-old', 'error' => 'old job failed' }
      deadline = Time.now.to_i - 60
      cr = waiting_cr(old_failure, state: :Running, status: 'Running', job_id: 'job-new', deadline_at: deadline)

      state = wait_state(cr)
      assert_equal 'waiting', state['state'], 'the new job still owns the pull'
      assert_equal deadline, state['deadline_at'], 'the new job keeps its original deadline'

      cr.scvmm_job_completion.stubs(:read_ready).returns(
        { 'state' => 'failed', 'job_id' => 'job-new', 'error' => 'new job failed' }
      )
      assert_equal 'ended', wait_state(cr)['state'],
                   'the failure of the job being waited for still ends the pull'
    end
  end

  def test_the_wait_ignores_a_ready_marker_from_an_older_job
    freeze_time do
      deadline = Time.now.to_i - 60
      old_ready = { 'state' => 'ready', 'job_id' => 'job-old', 'vm_id' => UUID }
      cr = waiting_cr(old_ready, state: :Running, status: 'Running', job_id: 'job-new', deadline_at: deadline)

      state = wait_state(cr)
      assert_equal 'waiting', state['state']
      assert_equal 'job-new', state['job_id']
      assert_equal deadline, state['deadline_at']

      cr.scvmm_job_completion.stubs(:read_ready).returns(
        { 'state' => 'ready', 'job_id' => 'job-new', 'vm_id' => UUID }
      )
      assert_equal 'ended', wait_state(cr, state)['state']
    end
  end

  def test_the_wait_does_not_adopt_an_unscoped_terminal_marker
    freeze_time do
      [
        { 'state' => 'failed', 'job_id' => 'job-other', 'error' => 'other job failed' },
        { 'state' => 'ready', 'job_id' => 'job-other', 'vm_id' => UUID },
        { 'state' => 'finished', 'job_id' => 'job-other', 'vm_id' => UUID }
      ].each do |marker|
        cr = waiting_cr(marker, state: :Running, status: 'Running')

        state = wait_state(cr)
        assert_equal 'waiting', state['state'],
                     'an unscoped ticket cannot accept another job\'s terminal marker'
        assert_nil state['job_id']
      end
    end
  end

  def test_the_wait_does_not_use_off_fallback_for_tagged_terminal_markers
    freeze_time do
      [
        { 'state' => 'failed', 'job_id' => 'job-other', 'error' => 'other job failed' },
        { 'state' => 'ready', 'job_id' => 'job-other', 'vm_id' => UUID },
        { 'state' => 'finished', 'job_id' => 'job-other', 'vm_id' => UUID }
      ].each do |marker|
        cr = waiting_cr(marker)

        assert_equal 'waiting', wait_state(cr)['state'],
                     "an off machine cannot satisfy the #{marker['state']} marker"
      end
    end
  end

  def test_a_captured_terminal_result_releases_the_handoff
    freeze_time do
      terminal = { 'state' => 'failed', 'job_id' => 'job-fast', 'error' => 'failed' }
      cr = waiting_cr(terminal, state: :Running, status: 'Running', job_id: 'job-fast')

      assert_equal 'ended', wait_state(cr)['state']
    end
  end

  def test_the_wait_keeps_job_and_deadline_from_one_matching_snapshot_across_polls
    freeze_time do
      retained_deadline = Time.now.to_i - 60
      old_marker = { 'state' => 'pending', 'job_id' => 'job-old', 'deadline_at' => Time.now.to_i + 900 }
      cr = waiting_cr(old_marker, state: :Running, status: 'Running',
                                  job_id: 'job-new', deadline_at: retained_deadline)
      last = { 'job_id' => 'job-new', 'deadline_at' => retained_deadline, 'probed_at' => Time.now.to_i }

      state = wait_state(cr, last)
      assert_equal 'waiting', state['state']
      assert_equal 'job-new', state['job_id']
      assert_equal retained_deadline, state['deadline_at']

      matching = { 'state' => 'pending', 'job_id' => 'job-new', 'deadline_at' => Time.now.to_i + 600 }
      cr.scvmm_job_completion.stubs(:read_ready).returns(matching)
      state = wait_state(cr, state)
      assert_equal 'job-new', state['job_id']
      assert_equal matching['deadline_at'], state['deadline_at']
    end
  end

  def test_the_wait_uses_one_marker_snapshot_when_the_marker_is_replaced
    freeze_time do
      retained_deadline = Time.now.to_i - 60
      replacement_deadline = Time.now.to_i + 600
      old_failure = { 'state' => 'failed', 'job_id' => 'job-old', 'error' => 'old job failed' }
      replacement = { 'state' => 'pending', 'job_id' => 'job-new', 'deadline_at' => replacement_deadline }
      cr = waiting_cr(old_failure, state: :Running, status: 'Running',
                                   job_id: 'job-new', deadline_at: retained_deadline)
      cr.scvmm_job_completion.stubs(:read_ready).returns(old_failure, replacement)

      state = wait_state(cr)

      assert_equal 'waiting', state['state'], 'the old job failure remains stale'
      assert_equal retained_deadline, state['deadline_at'], 'the replacement marker cannot change the deadline'
    end
  end

  def test_the_wait_reads_the_machine_at_most_every_thirty_seconds
    freeze_time do
      cr = waiting_cr(pending_marker(600))
      cr.expects(:scvmm_bootdisk_probe_machine).twice.returns(nil)

      last = wait_state(cr)
      travel 29.seconds
      last = wait_state(cr, last)
      travel 1.second
      wait_state(cr, last)
    end
  end

  # Whatever ends the wait, the transfer that follows refuses and leaves nothing behind.
  def test_a_failed_and_a_timed_out_wait_release_the_claim_and_the_iso
    [[{ 'state' => 'failed', 'error' => 'canceled' }, {}, /canceled/],
     [pending_marker(600), { state: nil, status: 'CreationFailed' }, /cannot carry a build/],
     [pending_marker(-3600), {}, /SCVMM has not finished/]].each do |marker, machine, refusal|
      cr = waiting_cr(marker, **machine)
      iso = "#{ride_record(:ticket, UUID)[:nonce]}.iso"

      assert_equal 'ended', wait_state(cr)['state']
      assert ForemanHyperv::BootdiskTransfer.staged_file(iso), 'the wait itself removes nothing'
      error = assert_raises(ForemanHyperv::OperationRefused) { finish_ride(cr, @claim) }
      assert_match refusal, error.message
      assert_nil ride_record(:ticket, UUID)
      assert_nil ForemanHyperv::BootdiskTransfer.staged_file(iso)
      again = assert_raises(ForemanHyperv::OperationRefused) { finish_ride(cr, @claim) }
      assert_match(/claim expired or was retired/, again.message)
    end
  end

  def test_the_wait_ends_when_the_claim_is_gone_or_replaced
    cr = waiting_cr(pending_marker(600))
    old = @claim
    stage_ticket
    current = @claim
    @claim = old
    assert_equal 'ended', wait_state(cr)['state'], 'a newer transfer has the machine'

    @claim = current
    cr.bootdisk_ride.abandon(UUID)
    assert_equal 'ended', wait_state(cr)['state']
  end

  def test_the_claim_and_the_staged_file_outlive_the_longest_wait
    longest = ForemanHyperv::ScvmmSettings::SCVMM_JOB_TIMEOUT_RANGE.max +
              ForemanHyperv::ScvmmBootdisk::SCVMM_FINISH_WAIT_SLACK

    assert_operator ForemanHyperv::BootdiskClaimStore::BOOTDISK_TICKET_TTL, :>, longest
    assert_operator ForemanHyperv::BootdiskTransfer::JANITOR_MAX_AGE, :>, longest
  end

  # ---- the identity alias: the reconciled VMId finds the frozen claim --------------

  def test_the_alias_lets_the_reconciled_identity_find_the_frozen_claim
    cr, = build_cr
    seed_ride(SCVMM_ID, { nonce: 'n-1' })
    Rails.cache.write(ALIAS_KEY, SCVMM_ID.downcase, expires_in: 60)

    ticket = cr.bootdisk_ride.active?(UUID)

    refute_nil ticket, 'the alias resolves the frozen claim under the reconciled id'
    assert_equal SCVMM_ID, ticket[:vm_id]
  end

  def test_abandoning_the_ride_retires_the_claim_the_alias_resolves
    cr, = build_cr
    seed_ride(SCVMM_ID, { nonce: 'n-1' })
    Rails.cache.write(ALIAS_KEY, SCVMM_ID.downcase, expires_in: 60)

    cr.bootdisk_ride.abandon(UUID)

    assert_nil ride_record(:ticket, SCVMM_ID), 'the claim leaves with the abandon'
    # The alias itself rides its TTL (it is retireable from the other
    # identity's call form); a stale alias resolves to the dead ticket and
    # answers nil — never a false claim.
    assert_nil cr.bootdisk_ride.active?(UUID), 'the alias now resolves to a dead ticket'
  end

  def test_a_stale_alias_resolves_to_a_dead_ticket_and_answers_nothing
    cr, = build_cr
    Rails.cache.write(ALIAS_KEY, SCVMM_ID.downcase, expires_in: 60)

    assert_nil cr.bootdisk_ride.active?(UUID), 'a stale alias is never a false claim'
  end

  # ---- the deferred power, gated on the build still being wanted --------------------

  def test_the_deferred_power_stands_down_when_the_host_left_build_mode
    cr, control = build_cr
    machine = TestSupport::ScvmmBootdiskMachineDouble.new(UUID, control: control)
    build_ride(cr)
    cr.stubs(:find_real_vm_by_uuid).returns(machine)
    stage_ticket(power: true)
    host = stub('host')
    host.stubs(:build?).returns(false)
    Host::Managed.stubs(:where).returns(mock('relation', first: host))
    cr.expects(:iso_detach).with(UUID).returns(true)

    assert finish_ride(cr, @claim)

    assert_equal 0, machine.starts, 'the machine stays as it is'
    assert_equal 0, control.call_count(:start_scvmm_vm)
    assert_nil ride_record(:power, UUID), 'the mark is spent whatever the start does'
  end

  def test_the_deferred_power_rides_when_the_host_still_builds
    cr, control = build_cr
    machine = TestSupport::ScvmmBootdiskMachineDouble.new(UUID, control: control)
    build_ride(cr)
    cr.stubs(:find_real_vm_by_uuid).returns(machine)
    stage_ticket(power: true)
    host = stub('host')
    host.stubs(:build?).returns(true)
    Host::Managed.stubs(:where).returns(mock('relation', first: host))

    assert finish_ride(cr, @claim)

    assert_equal 1, machine.starts, 'the build still wants the media — the machine boots'
    assert_equal 1, control.call_count(:start_scvmm_vm)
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

    assert_equal ['C:\\VMs', 'C:\\Disks'], cr.send(:storage_roots)
  end
end
