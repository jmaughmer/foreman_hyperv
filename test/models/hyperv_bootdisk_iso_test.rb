# frozen_string_literal: true

require 'test_helper'
require 'active_support/test_case'
require 'digest'
require_relative '../support/fake_cache_store'
require 'tmpdir'
require 'fileutils'
require 'foreman_tasks/test_helpers'
require_relative '../support/const_visibility'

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

# bootdisk PR-2: the iso_* quartet the foreman_bootdisk orchestration calls on
# the COMPUTE RESOURCE (contract verbatim from the installed
# foreman_bootdisk-24.1.0, Orchestration::Compute):
#
#   iso_upload(isofile, uuid, storage_id:)   before_build prio 6
#   iso_attach(File.basename(isofile), uuid, storage_id:) before_build prio 900
#   iso_detach(uuid)                         after_build prio 52
#   iso_delete(isofile, uuid)                after_build prio 53
#
# The transfer rides Decision 2's pull: the plugin stages the ISO under an
# unguessable nonce, the HOST fetches it over HTTP through fog's
# fetch_url_to_path (which verifies status, byte count and sha256 on the host
# BEFORE the file takes its final name), and the staged copy is deleted in an
# ensure either way. The host-side file is named for the ISO's basename —
# iso_attach and iso_delete receive that basename and no nonce, so the nonce
# protects the URL, never the path.
#
# This suite folds three semantics back in, all of them
# proven by core code, not taste: (1) the after_build steps run INSIDE the
# /unattended/built save and core fails the whole save on a falsy step answer,
# so detach and delete — cleanup steps
# that run on EVERY build and are legitimately "nothing to do" most times —
# answer true always and log what they skipped; attach and upload keep
# raising, because a bootdisk that did not mount is a build that must not
# complete. (2) The machine is read through fog's own shape (state/generation
# enums, computer_name) and the ride refuses a machine that is not Off, not
# UEFI, or hosted on a cluster node this endpoint cannot write — the same
# fail-closed node rule every other cluster operation rides. (3) The staged
# file is chmod 0644 + fsynced BEFORE the flip into the served root, and the
# URL is computed BEFORE anything is written, so a blank unattended URL cannot
# orphan a served ISO.
#
# fog is a recording stub here (the fork's Fog.mock! ban); every refusal is
# asserted to happen BEFORE any fog call. The machine stub answers in the
# shapes fog's server model MEASURES (state/generation are hypervenum symbols,
# computer_name is the node that answered) — review's point #2 was that the
# previous stub answered a power_state no Hyper-V server has.
class HypervBootdiskIsoTest < ActiveSupport::TestCase
  # Makes ForemanTasks.async_task execute the real plan inline, so the ride
  # task is tested through dynflow rather than by hand-calling phases.
  include ForemanTasks::TestHelpers::WithInThreadExecutor

  UUID = '1c51c4ee-df90-4cee-a9f7-218888711248'
  CR_URL = 'https://hyperv.example.com:5985'
  BOOT_ORDER_ROWS = [
    { position: 1, boot_type: 'Network', device_text: 'VMNetworkAdapter (Name =  Ethernet 0)',
      device_id: 'Microsoft:1', firmware_path: '' },
    { position: 2, boot_type: 'Drive', device_text: 'HardDiskDrive (Name = disk.vhdx)',
      device_id: 'Microsoft:2', firmware_path: '' },
    { position: 3, boot_type: 'File', device_text: '', device_id: '', firmware_path: '\EFI\BOOT\BOOTX64.EFI' }
  ].freeze

  # Answers what Fog::Hyperv::Compute::Server really exposes (server.rb): the
  # hypervenum symbols for state and generation, and the computer_name of the
  # node that printed the row — the same reading_node input every other
  # cluster decision in this plugin uses.
  class MachineStub
    attr_reader :id, :state, :generation, :computer_name, :service, :path, :starts, :teardowns

    def initialize(id = HypervBootdiskIsoTest::UUID, state: :Off, generation: :UEFI,
                   computer_name: 'NODE1', secure_boot: false, service: nil, path: nil)
      @id = id
      @state = state
      @generation = generation
      @computer_name = computer_name
      @secure_boot = secure_boot
      @path = path
      # fog models carry the client they were read through; the contract sends the
      # detach over it. nil pins the belt: a model without one falls back to
      # the endpoint client.
      @service = service
    end

    # The live firmware read the attach step asks before switching the
    # Secure Boot template: FogExtensions::Hyperv::Server#foreman_firmware_type
    # (fog_extensions/hyperv/server.rb) — 'bios' for Gen1, 'uefi_secure_boot'
    # only when the firmware reads back on. The stub answers the REAL models
    # shape, which is why this file changes with the implementation rather
    # than silently passing on a stub-shaped model that never grew the method.
    def foreman_firmware_type
      return 'bios' if generation == :BIOS

      @secure_boot ? 'uefi_secure_boot' : 'uefi'
    end

    # The fog model power-on the task and the un-deferred start_vm reach.
    def start
      @starts = (starts || 0) + 1
      true
    end

    # Fog models answer ready? for a machine that answers its reads.
    def ready?
      @state == :Running
    end

    def reload
      self
    end

    # Fog::Hyperv::Compute::Server#teardown takes ONLY keyword arguments; the
    # ride stand-in's method_missing must forward them as keywords: a folded
    # positional hash kills host delete with ArgumentError.
    def teardown(delete_vhd_paths: [], underlying: false, remove_cluster_role: false)
      @teardowns = (@teardowns || []) << { delete_vhd_paths: delete_vhd_paths, underlying: underlying,
                                           remove_cluster_role: remove_cluster_role }
      true
    end
  end

  setup do
    @previous_cache = Rails.cache
    Rails.cache = TestSupport::FakeCacheStore.new
    @served = Dir.mktmpdir('bd-served')
    @staging = Dir.mktmpdir('bd-staging')
    ForemanHyperv::BootdiskTransfer.served_root = @served
    ForemanHyperv::BootdiskTransfer.staging_root = @staging
    Setting.stubs(:[]).returns('http://foreman.test')
    # The base-URL override is blank (the shipped default) so the unattended
    # URL above is what derives the pull URL — the catch-all would otherwise
    # silently answer the override with the same string and hide which
    # setting is actually driving.
    Setting.stubs(:[]).with(:hyperv_bootdisk_pull_base_url).returns('')
    # The thumbprint key answers blank (the shipped default) for the same
    # reason: the catch-all would hand the pin gate a string that is not a
    # SHA-256 thumbprint, and every pull in the suite would refuse. The
    # three pin tests stub the key themselves to drive the gate.
    Setting.stubs(:[]).with(:hyperv_bootdisk_pull_ca_thumbprint).returns('')
    # The allow-HTTP key answers true (the shipped default) for the same
    # reason: the catch-all would hand the fail-closed boolean gate a URL
    # string, and every pull in the suite would refuse.
    Setting.stubs(:[]).with(:hyperv_bootdisk_allow_http_pull).returns(true)
    # PR-3's stage() gate was the Apache drop-in check; PR 4 replaced it with
    # a TCP reachability probe of the pull URL (the controller serves the
    # pull, so the drop-in question is gone). This suite tests the STORE, not
    # the endpoint: answer the probe satisfied and let
    # hyperv_bootdisk_endpoint_test own that contract. Without this the CI
    # box would open real (or timing-out) connections to foreman.test.
    ForemanHyperv::BootdiskTransfer.stubs(:pull_url_reachable?).returns(true)
  end

  teardown do
    ForemanHyperv::BootdiskTransfer.served_root = nil
    ForemanHyperv::BootdiskTransfer.staging_root = nil
    # The async handoff tests mint ride claims; one leaking into an unrelated
    # attach/detach/delete test turns it into a silent no-op. The
    # attach record leaks into a later eject test as a stale needle.
    Rails.cache.delete(TICKET_KEY)
    Rails.cache.delete(POWER_KEY)
    Rails.cache.delete(TASK_KEY)
    Rails.cache.delete(ATTACH_KEY)
    # Attaches warm the cluster route (the identity proof); one leaking into
    # an unrelated test turns its eager find_vm_by_uuid into a lazy routed
    # machine its doubles never agreed to answer.
    route_cr = ForemanHyperv::Hyperv.new(name: 'test-cr', url: CR_URL, user: 'u', password: 'p')
    route_cr.stubs(:id).returns(7) # the id every build_cr answers with
    route_cr.drop_cluster_route(UUID)
    FileUtils.remove_entry(@served) if @served && File.directory?(@served)
    FileUtils.remove_entry(@staging) if @staging && File.directory?(@staging)
    Rails.cache = @previous_cache
  end

  # ---- the recording fog ------------------------------------------------------

  # The three fields fog's PSError carries a failed shell out with it.
  ShellOut = Struct.new(:stdout, :stderr, :exitcode)

  class FogBootdisk
    attr_reader :calls
    attr_accessor :dvd_rows, :fetch_answer, :remove_answers,
                  :raise_eject, :raise_remove_paths, :on_fetch, :raise_fetch, :eject_answer

    # dvd_rows carries fog's MEASURED live answers: nil (no drive), ONE bare
    # Hash (the VM has one drive), an Array of Hashes (several).
    def initialize(dvd_rows: { id: 'dvd-1', vm_id: HypervBootdiskIsoTest::UUID, path: nil },
                   fetch_answer: nil, remove_answers: {},
                   host_name: 'NODE1')
      @calls = []
      @dvd_rows = dvd_rows
      @fetch_answer = fetch_answer
      @remove_answers = remove_answers
      @raise_eject = false
      @raise_remove_paths = []
      @on_fetch = nil
      @raise_fetch = false
      @host_name = host_name
      @refuses_foreign_hosts = false
      # Post-fix fog answers the eject with the re-read drive row; the default
      # models the successful eject that read proves — an emptied drive. A nil
      # answer is the defensive case the plugin's proof must not celebrate.
      @eject_answer = { id: 'dvd-1', vm_id: HypervBootdiskIsoTest::UUID, path: '' }
    end

    # exact-host gate, the shape the contract rides: this client dials
    # ONLY its own host, and a request carrying another node's
    # computer_name raises the "Refusing to connect" PSError
    # before the call is even recorded. Deliberately STRICTER than fog:
    # fog's host_matches? also admits a dotless wanted name as the first
    # label of a registered host (winrm.rb:284-292); these fixtures use
    # exact names, and the stricter rule can never false-green.
    def refuses_foreign_hosts!
      @refuses_foreign_hosts = true
    end

    def gate_host!(computer_name)
      return unless @refuses_foreign_hosts
      return if computer_name.nil? || computer_name.to_s.casecmp(@host_name).zero?

      raise Fog::Hyperv::Errors::PSError,
            "Refusing to connect to #{computer_name}: this client serves #{@host_name} only"
    end

    def get_vm_dvd_drive(vm_id:, **rest)
      gate_host!(rest[:computer_name])
      @calls << [:get_vm_dvd_drive, vm_id]
      @dvd_rows
    end

    def attach_vm_boot_dvd(vm_id:, path:, secure_boot_template: nil, **rest)
      gate_host!(rest[:computer_name])
      @calls << [:attach_vm_boot_dvd, vm_id, path, secure_boot_template, rest]
      HypervBootdiskIsoTest::BOOT_ORDER_ROWS
    end

    def eject_vm_dvd_drive(id:, vm_id:, **rest)
      gate_host!(rest[:computer_name])
      @calls << [:eject_vm_dvd_drive, id, vm_id]
      if @raise_eject
        raise Fog::Hyperv::Errors::PSError.new(ShellOut.new('', 'eject failed (test)', 1),
                                               'eject failed (test)')
      end

      # The eject's post-read: fog answers the drive row after the eject, and
      # a Path that survives it is the disc still sitting in the drive.
      @eject_answer
    end

    def fetch_url_to_path(url:, path:, sha256:, size:, **options)
      gate_host!(options[:computer_name])
      @calls << [:fetch_url_to_path, url, path, sha256, size, options]
      # The mid-pull seam: on_fetch runs exactly while the bytes are in
      # flight, and raise_fetch answers the transport failure a real pull
      # meets as a raised error rather than a short byte count.
      on_fetch&.call
      if @raise_fetch
        raise Fog::Hyperv::Errors::PSError.new(ShellOut.new('', 'the pull connection died (test)', 1),
                                               'the pull connection died (test)')
      end

      fetch_answer.nil? ? size : fetch_answer
    end

    # One batched call sweeps every reported root: fog answers each target
    # with removed or error, so a root that refuses on the wire is reported
    # per target and the rest of the sweep still ran. The sweep names the
    # node holding the machine, and the exact-host gate holds as everywhere.
    def remove_files(targets:, **rest)
      gate_host!(rest[:computer_name])
      @calls << [:remove_files, targets, rest]
      targets.map do |target|
        path = target[:path]
        if @raise_remove_paths.include?(path)
          { removed: false, error: 'remove failed (test)' }
        else
          { removed: remove_answers[path.downcase] == true }
        end
      end
    end
  end

  # Captures log lines so a test can pin WHAT a line says, not just that the
  # step logged at all (the review iso_delete shadow made the words a
  # correctness surface).
  class LogCapture
    attr_reader :lines

    def initialize
      @lines = []
    end

    %i[debug info warn error fatal].each do |level|
      define_method(level) { |message, *_rest| @lines << message.to_s }
    end
  end

  def build_cr(fog, roots: ['C:\VMs', 'C:\ClusterStorage\Volume1'], state: :Off,
               generation: :UEFI, sb: false,
               machine: MachineStub.new(UUID, state: state, generation: generation, secure_boot: sb, service: fog),
               cluster: nil, serves: true)
    cr = ForemanHyperv::Hyperv.new(name: 'test-cr', url: CR_URL, user: 'u', password: 'p')
    cr.stubs(:id).returns(7) # a persisted resource: the route cache is keyed by it
    cr.stubs(:client).returns(fog)
    cr.stubs(:storage_roots).returns(roots)
    cr.stubs(:find_vm_by_uuid).returns(machine)
    cr.stubs(:find_real_vm_by_uuid).returns(machine)
    cr.stubs(:endpoint_cluster).returns(cluster)
    cr.stubs(:cluster_endpoint?).returns(!cluster.nil?)
    cr.stubs(:endpoint_serves_node?).returns(serves)
    [cr, fog]
  end

  def make_iso(dir, name = 'host.example.com.iso', bytes: 'ISO-PAYLOAD')
    path = File.join(dir, name)
    File.binwrite(path, bytes)
    path
  end

  TICKET_KEY = "foreman_hyperv/bootdisk_pull/#{UUID}".freeze
  POWER_KEY = "foreman_hyperv/bootdisk_power/#{UUID}".freeze
  TASK_KEY = "foreman_hyperv/bootdisk_task/#{UUID}".freeze
  ATTACH_KEY = "foreman_hyperv/bootdisk_attach/#{UUID}".freeze

  # A staged ride exactly as bootdisk_ticket_async? mints it: the staged
  # bytes on the shelf and a ticket in the cache that names them.
  def stage_ticket(extra = {})
    staged = ForemanHyperv::BootdiskTransfer.stage(make_iso(Dir.mktmpdir('bd-iso')), machine: UUID)
    Rails.cache.write(TICKET_KEY, { vm_id: UUID, url: staged.url, nonce: staged.nonce,
                                    sha256: staged.sha256, bytes: staged.bytes,
                                    target: 'C:\VMs\host.example.com.iso', root: 'C:\VMs',
                                    node: 'NODE1' }.merge(extra), expires_in: 60)
    staged
  end

  # ---- the transfer store -----------------------------------------------------

  test 'stage copies under an unguessable nonce, never renames the source away, and places atomically' do
    src = make_iso(@staging)
    staged = ForemanHyperv::BootdiskTransfer.stage(src, machine: UUID)

    assert_match(/\A[0-9a-f]{32}\z/, staged.nonce)
    assert File.file?(src), 'stage COPIES: the worker still owns its ISO (EXDEV across PrivateTmp forbids the rename)'
    final = File.join(@served, "#{staged.nonce}.iso")
    assert File.file?(final), 'the served placement is <nonce>.iso under the served root'
    assert_equal File.binread(src), File.binread(final)
    assert Dir.children(@staging).none? { |f| f.end_with?('.part') }, 'no temp survivor in the staging root'
  end

  test 'the sidecar follows the janitor contract: staging- name in the unserved root, host and verifiers inside' do
    src = make_iso(@staging)
    staged = ForemanHyperv::BootdiskTransfer.stage(src, machine: UUID)

    sidecar = File.join(@staging, "staging-#{staged.nonce}.json")
    assert File.file?(sidecar),
           'sidecars match the staging-* pattern the janitor sweeps, in the root that is never served'
    meta = JSON.parse(File.read(sidecar))
    assert_equal staged.nonce, meta['nonce']
    assert_equal UUID, meta['machine'], 'the sidecar names the machine the ride is for (plan v10 Decision 4)'
    assert_equal staged.sha256, meta['sha256']
    assert_equal staged.bytes, meta['bytes']
    assert_equal File.basename(src), meta['source']
    # The janitor's age decision reads MTIME, never this field — but it is
    # recorded, and an unparseable value here must not be a timestamp at all.
    assert_kind_of String, meta['staged_at']
    # The digest describes the bytes that were SERVED, not the worker's file:
    # equal here because the copy is byte-identical, pinned because the
    # verifier fog checks is THIS value.
    assert_equal Digest::SHA256.file(File.join(@served, "#{staged.nonce}.iso")).hexdigest, staged.sha256
  end

  test 'the served copy is world-readable 0644 and fsynced before the flip, whatever the source mode was' do
    src = make_iso(@staging)
    File.chmod(0o600, src) # a PrivateTmp worker under a 077 umask generates exactly this

    staged = ForemanHyperv::BootdiskTransfer.stage(src, machine: UUID)
    mode = File.stat(File.join(@served, "#{staged.nonce}.iso")).mode & 0o777

    assert_equal 0o644, mode,
                 'the pull endpoint (and any X-Sendfile front end) must read the shelf file ' \
                 'whatever the worker umask was'
  end

  test 'a blank URL pair refuses BEFORE anything is staged — no orphan can enter the served root' do
    Setting.stubs(:[]).with(:unattended_url).returns('')
    Setting.stubs(:[]).with(:hyperv_bootdisk_pull_base_url).returns('')
    src = make_iso(Dir.mktmpdir('bd-src'))

    assert_raises(ForemanHyperv::OperationRefused) { ForemanHyperv::BootdiskTransfer.stage(src, machine: UUID) }
    assert_empty Dir.children(@served), 'the URL is computed before the first write: a refused stage leaves no orphan'
    assert_empty Dir.children(@staging)
  end

  test 'a failed flip cleans the temp AND the sidecar, not just the temp' do
    src = make_iso(Dir.mktmpdir('bd-src'))
    FileUtils.stubs(:mv).raises(Errno::EACCES)

    assert_raises(Errno::EACCES) { ForemanHyperv::BootdiskTransfer.stage(src, machine: UUID) }
    assert_empty Dir.children(@staging), 'a sidecar whose ISO never landed is a sidecar the janitor would chase forever'
    assert_empty Dir.children(@served), 'nothing reached the served root'
  end

  test 'a cross-filesystem flip that fails mid-copy leaves NO partial file in the served root' do
    src = make_iso(Dir.mktmpdir('bd-src'))
    # A cross-device FileUtils.mv is copy-then-unlink: it writes into the REAL
    # target name and can fail partway. Mocha's stub
    # block is not an implementation hook, so the real method is replaced for
    # the duration of the test and restored after.
    original = FileUtils.method(:mv)
    FileUtils.define_singleton_method(:mv) do |_from, to|
      FileUtils.touch(to)
      raise Errno::EACCES
    end

    assert_raises(Errno::EACCES) { ForemanHyperv::BootdiskTransfer.stage(src, machine: UUID) }
    assert_empty Dir.children(@served),
                 'the served root holds ONLY complete files: a half-written flip target is swept too'
    assert_empty Dir.children(@staging)
  ensure
    FileUtils.define_singleton_method(:mv, original)
  end

  test 'the stage url is the unattended URL plus the nonce path' do
    staged = ForemanHyperv::BootdiskTransfer.stage(make_iso(@staging))
    assert_equal "http://foreman.test/bootdisk-pull/#{staged.nonce}.iso", staged.url
  end

  test 'discard removes the served ISO and its sidecar, and is an answer-free no-op when they are gone' do
    src = make_iso(Dir.mktmpdir('bd-src'))
    staged = ForemanHyperv::BootdiskTransfer.stage(src, machine: UUID)
    ForemanHyperv::BootdiskTransfer.discard(staged.nonce)
    assert_empty Dir.children(@served)
    assert_empty Dir.children(@staging)
    assert File.file?(src), 'discard takes the shelf, never the copy the worker still owns'
    assert_nothing_raised { ForemanHyperv::BootdiskTransfer.discard(staged.nonce) }
  end

  test 'discard refuses to touch anything a nonce-shaped name does not cover' do
    File.write(File.join(@served, '..iso'), 'x')
    ForemanHyperv::BootdiskTransfer.discard('..')
    assert File.file?(File.join(@served, '..iso')), 'an unparseable nonce never becomes a filesystem argument'
  end

  # ---- iso_upload --------------------------------------------------------------

  test 'iso_upload stages, hands the host a verified pull, and leaves nothing staged behind' do
    iso = make_iso(Dir.mktmpdir('bd-iso'))
    cr, fog = build_cr(FogBootdisk.new)

    answer = cr.iso_upload(iso, UUID, storage_id: 'C:\ClusterStorage\Volume1')

    assert_equal File.size(iso), answer
    pull = fog.calls.find { |c| c.first == :fetch_url_to_path }
    assert_not_nil pull, 'the host must be told to pull'
    _tag, url, path, sha256, size = pull
    assert_match(%r{\Ahttp://foreman\.test/bootdisk-pull/[0-9a-f]{32}\.iso\z}, url)
    assert_equal "C:\\ClusterStorage\\Volume1\\#{File.basename(iso)}", path,
                 'the host-side name is the ISO basename — iso_attach/iso_delete receive no nonce'
    assert_equal Digest::SHA256.file(iso).hexdigest, sha256
    assert_equal File.size(iso), size
    assert_equal 'NODE1', pull[5][:computer_name], 'the pull dials the node the machine answered from'
    assert_empty Dir.children(@served), 'the staged copy is gone on success'
  end

  # The optional certificate pin: blank keeps the host's own validation; a
  # SHA-256 thumbprint rides the pull as the pin; anything else refuses
  # before the wire rather than silently downgrading the trust decision.
  # The suite's setup stubs Setting.[] with a catch-all, so each test pins
  # the key explicitly — the same idiom the base-URL stub rides, and the
  # registry read itself is Foreman's own contract, not this plugin's.
  test 'a configured CA thumbprint rides the pull as the pin the host verifies' do
    iso = make_iso(Dir.mktmpdir('bd-iso'))
    cr, fog = build_cr(FogBootdisk.new)
    Setting.stubs(:[]).with(:hyperv_bootdisk_pull_base_url).returns('https://foreman.test')
    Setting.stubs(:[]).with(:hyperv_bootdisk_pull_ca_thumbprint).returns('ab' * 32)

    cr.iso_upload(iso, UUID, storage_id: 'C:\ClusterStorage\Volume1')

    pull = fog.calls.find { |c| c.first == :fetch_url_to_path }
    assert_equal 'ab' * 32, pull[5][:ca_thumbprint]
  end

  test 'a thumbprint that is not a SHA-256 thumbprint refuses before the wire' do
    iso = make_iso(Dir.mktmpdir('bd-iso'))
    cr, fog = build_cr(FogBootdisk.new)
    Setting.stubs(:[]).with(:hyperv_bootdisk_pull_base_url).returns('https://foreman.test')
    Setting.stubs(:[]).with(:hyperv_bootdisk_pull_ca_thumbprint).returns('deadbeef')

    error = assert_raises(ForemanHyperv::OperationRefused) do
      cr.iso_upload(iso, UUID, storage_id: 'C:\ClusterStorage\Volume1')
    end

    assert_includes error.message, 'hyperv_bootdisk_pull_ca_thumbprint',
                    'the refusal names the setting the operator must fix'
    assert_empty fog.calls.select { |c| c.first == :fetch_url_to_path },
                 'the refusal lands before the pull is ever asked for'
    assert_empty Dir.children(@served), 'and before anything is left on the shelf'
  end

  test 'a blank thumbprint setting rides no pin' do
    iso = make_iso(Dir.mktmpdir('bd-iso'))
    cr, fog = build_cr(FogBootdisk.new)
    Setting.stubs(:[]).with(:hyperv_bootdisk_pull_ca_thumbprint).returns('')

    cr.iso_upload(iso, UUID, storage_id: 'C:\ClusterStorage\Volume1')

    pull = fog.calls.find { |c| c.first == :fetch_url_to_path }
    assert_nil pull[5][:ca_thumbprint], 'blank keeps the host\'s own certificate validation'
  end

  test 'iso_upload deletes the staged copy even when the pull fails, and the failure travels' do
    iso = make_iso(Dir.mktmpdir('bd-iso'))
    fog = FogBootdisk.new
    fog.fetch_answer = File.size(iso) - 1 # a short pull is a failure the host reported as success
    cr, = build_cr(fog)

    assert_raises(ForemanHyperv::OperationRefused) { cr.iso_upload(iso, UUID, storage_id: 'C:\VMs') }
    assert_empty Dir.children(@served), 'the ensure deletes even on failure — a leaked served ISO is a leak forever'
  end

  test 'iso_upload refuses a machine that is not Off before staging anything — a refused rebuild pulls no 245 MB' do
    iso = make_iso(Dir.mktmpdir('bd-iso'))
    cr, fog = build_cr(FogBootdisk.new, state: :Running)

    error = assert_raises(ForemanHyperv::OperationRefused) { cr.iso_upload(iso, UUID, storage_id: 'C:\VMs') }
    assert_includes error.message, :Running.inspect
    assert_empty fog.calls
    assert_empty Dir.children(@served)
  end

  test 'iso_upload rides a generation 1 machine: the BIOS machine boots the DVD natively' do
    iso = make_iso(Dir.mktmpdir('bd-iso'))
    cr, fog = build_cr(FogBootdisk.new, generation: :BIOS)

    assert_equal File.size(iso), cr.iso_upload(iso, UUID, storage_id: 'C:\VMs')
    assert(fog.calls.any? { |c| c.first == :fetch_url_to_path })
  end

  test 'iso_upload refuses when the machine answers no server at all, naming the uuid' do
    iso = make_iso(Dir.mktmpdir('bd-iso'))
    cr, = build_cr(FogBootdisk.new, machine: nil)

    error = assert_raises(ForemanHyperv::OperationRefused) { cr.iso_upload(iso, UUID, storage_id: 'C:\VMs') }
    assert_includes error.message, UUID
  end

  test 'iso_upload on a clustered CR pulls through the client of the node that holds the machine' do
    iso = make_iso(Dir.mktmpdir('bd-iso'))
    owner = FogBootdisk.new(host_name: 'NODE2')
    owner.refuses_foreign_hosts!
    endpoint = FogBootdisk.new
    endpoint.refuses_foreign_hosts!
    machine = MachineStub.new(UUID, computer_name: 'NODE2', service: owner)
    cr, = build_cr(endpoint, machine: machine, cluster: Object.new, serves: false)

    assert_equal File.size(iso), cr.iso_upload(iso, UUID, storage_id: 'C:\VMs')
    pull = owner.calls.find { |c| c.first == :fetch_url_to_path }
    assert_not_nil pull, 'the owning node pulls: the shared volume it lands on is only reachable there'
    assert_equal 'NODE2', pull[5][:computer_name]
    assert_empty endpoint.calls, 'the endpoint client dialing another node would meet fogs exact-host refusal'
  end

  test 'iso_upload works on a clustered CR when the endpoint node itself hosts the machine' do
    iso = make_iso(Dir.mktmpdir('bd-iso'))
    cr, fog = build_cr(FogBootdisk.new, cluster: Object.new, serves: true)

    assert_equal File.size(iso), cr.iso_upload(iso, UUID, storage_id: 'C:\VMs')
    assert(fog.calls.any? { |c| c.first == :fetch_url_to_path })
  end

  test 'iso_upload refuses a storage the host never reported before any fog call' do
    iso = make_iso(Dir.mktmpdir('bd-iso'))
    cr, fog = build_cr(FogBootdisk.new)

    error = assert_raises(ArgumentError) { cr.iso_upload(iso, UUID, storage_id: 'D:\SomewhereElse') }
    # Cite the storage_id exactly as the message renders it (inspect doubles the backslash).
    assert_includes error.message, 'D:\SomewhereElse'.inspect
    assert_includes error.message, 'Nothing was transferred.'
    assert_includes error.message, 'C:\VMs'.inspect, 'roots render the way the refusal cites storage_id'
    assert_empty fog.calls
  end

  test 'iso_upload reads the reported roots exactly once even when it refuses' do
    iso = make_iso(Dir.mktmpdir('bd-iso'))
    cr, = build_cr(FogBootdisk.new)
    cr.expects(:storage_roots).once.returns(['C:\VMs'])

    assert_raises(ArgumentError) { cr.iso_upload(iso, UUID, storage_id: 'D:\Elsewhere') }
  end

  test 'iso_upload accepts a storage the host reported spelled differently, and writes with the host spelling' do
    iso = make_iso(Dir.mktmpdir('bd-iso'))
    cr, fog = build_cr(FogBootdisk.new)

    cr.iso_upload(iso, UUID, storage_id: 'c:\\ClusterStorage\\Volume1\\')

    pull = fog.calls.find { |c| c.first == :fetch_url_to_path }
    assert_equal "C:\\ClusterStorage\\Volume1\\#{File.basename(iso)}", pull[2]
  end

  test 'iso_upload accepts a storage_id under a reported root and writes where the transfer lands' do
    iso = make_iso(Dir.mktmpdir('bd-iso'))
    cr, fog = build_cr(FogBootdisk.new)

    cr.iso_upload(iso, UUID, storage_id: 'C:\\ClusterStorage\\Volume1\\VirtualMachines\\tag-dir')

    pull = fog.calls.find { |c| c.first == :fetch_url_to_path }
    assert_equal "C:\\ClusterStorage\\Volume1\\VirtualMachines\\tag-dir\\#{File.basename(iso)}", pull[2]
  end

  test 'iso_upload refuses a sibling spelling the separator boundary rules out' do
    iso = make_iso(Dir.mktmpdir('bd-iso'))
    cr, fog = build_cr(FogBootdisk.new)

    # C:\VMsx starts with the string C:\VMs — the boundary (root + separator)
    # is what keeps the sibling from answering for the reported root.
    assert_raises(ArgumentError) { cr.iso_upload(iso, UUID, storage_id: 'C:\\VMsx\\sub') }
    assert_empty fog.calls
  end

  test 'iso_upload containment is case- and separator-insensitive on both sides' do
    iso = make_iso(Dir.mktmpdir('bd-iso'))
    cr, fog = build_cr(FogBootdisk.new, roots: ['c:\\vms\\'])

    cr.iso_upload(iso, UUID, storage_id: 'C:\\VMS\\sub\\')

    pull = fog.calls.find { |c| c.first == :fetch_url_to_path }
    assert_equal "C:\\VMS\\sub\\#{File.basename(iso)}", pull[2]
  end

  test 'iso_upload refuses missing inputs with ArgumentError and touches nothing' do
    iso = make_iso(Dir.mktmpdir('bd-iso'))
    cr, fog = build_cr(FogBootdisk.new)

    assert_raises(ArgumentError) { cr.iso_upload(iso, '', storage_id: 'C:\VMs') }
    assert_raises(ArgumentError) { cr.iso_upload(iso, UUID, storage_id: nil) }
    assert_raises(ArgumentError) { cr.iso_upload(File.join(@served, 'never-built.iso'), UUID, storage_id: 'C:\VMs') }
    assert_empty fog.calls
  end

  test 'iso_upload refuses a storage_id with traversal segments before any fog call' do
    iso = make_iso(Dir.mktmpdir('bd-iso'))
    cr, fog = build_cr(FogBootdisk.new)

    error = assert_raises(ArgumentError) do
      cr.iso_upload(iso, UUID, storage_id: 'C:\ClusterStorage\Volume1\..\..\Windows\System32')
    end
    assert_includes error.message, 'traversal'
    assert_empty fog.calls, 'the refusal lands before any fog call'
  end

  test 'iso_upload refuses a storage_id with forward slashes before any fog call' do
    iso = make_iso(Dir.mktmpdir('bd-iso'))
    cr, fog = build_cr(FogBootdisk.new)

    error = assert_raises(ArgumentError) do
      cr.iso_upload(iso, UUID, storage_id: 'C:/ClusterStorage/Volume1')
    end
    assert_includes error.message, 'forward slash'
    assert_empty fog.calls
  end

  test 'iso_upload refuses a storage_id with control characters before any fog call' do
    iso = make_iso(Dir.mktmpdir('bd-iso'))
    cr, fog = build_cr(FogBootdisk.new)

    error = assert_raises(ArgumentError) do
      cr.iso_upload(iso, UUID, storage_id: "C:\\ClusterStorage\\Volume1\n")
    end
    assert_includes error.message, 'control character'
    assert_empty fog.calls
  end

  test 'iso_attach refuses a storage_id with traversal segments before any fog call' do
    cr, fog = build_cr(FogBootdisk.new)

    error = assert_raises(ArgumentError) do
      cr.iso_attach('host.example.com.iso', UUID, storage_id: 'C:\ClusterStorage\Volume1\..\..\Windows\System32')
    end
    assert_includes error.message, 'traversal'
    assert_empty fog.calls
  end

  test 'iso_attach refuses a storage_id with forward slashes before any fog call' do
    cr, fog = build_cr(FogBootdisk.new)

    error = assert_raises(ArgumentError) do
      cr.iso_attach('host.example.com.iso', UUID, storage_id: 'C:/ClusterStorage/Volume1')
    end
    assert_includes error.message, 'forward slash'
    assert_empty fog.calls
  end

  test 'iso_attach refuses a storage_id with control characters before any fog call' do
    cr, fog = build_cr(FogBootdisk.new)

    error = assert_raises(ArgumentError) do
      cr.iso_attach('host.example.com.iso', UUID, storage_id: "C:\\ClusterStorage\\Volume1\t")
    end
    assert_includes error.message, 'control character'
    assert_empty fog.calls
  end

  # ---- iso_attach --------------------------------------------------------------

  test 'iso_attach rides the fog compound with the host path and the holding node, and nothing else' do
    cr, fog = build_cr(FogBootdisk.new)

    cr.expects(:storage_roots).once.returns(['C:\VMs'])

    assert cr.iso_attach('host.example.com.iso', UUID, storage_id: 'C:\VMs')
    # The drive find-or-add, the generation branch and the boot-order
    # read-back/restore live in fogs script now: the plugin rides ONE call,
    # and the call threads the machine-owning node.
    assert_equal [[:attach_vm_boot_dvd, UUID, 'C:\VMs\host.example.com.iso', nil,
                   { computer_name: 'NODE1' }]], fog.calls
    assert_nil cr.cluster_route_identity(UUID),
               'the route cache is a cluster mechanism: a stand-alone attach has no role ladder ' \
               'behind the name, and caching one there would dial through it'
  end

  test 'iso_attach contains a storage_id under a reported root and mounts where the transfer lands' do
    cr, fog = build_cr(FogBootdisk.new)

    assert cr.iso_attach('host.example.com.iso', UUID, storage_id: 'C:\\VMs\\sub')

    assert_equal [[:attach_vm_boot_dvd, UUID, 'C:\\VMs\\sub\\host.example.com.iso', nil,
                   { computer_name: 'NODE1' }]], fog.calls
  end

  test 'iso_attach refuses a machine that is not powered off, rendering the state fog answered' do
    cr, fog = build_cr(FogBootdisk.new, state: :Running)

    error = assert_raises(ForemanHyperv::OperationRefused) do
      cr.iso_attach('host.example.com.iso', UUID, storage_id: 'C:\VMs')
    end
    # server.state is the fog enum that decided it; Hyper-V servers have no power_state.
    assert_includes error.message, :Running.inspect
    assert_empty fog.calls
  end

  # The first pass REFUSED a BIOS machine (the ride ended in a UEFI boot-order
  # write) and a Secure Boot machine (the shim was never booted under the
  # default MicrosoftWindows template). PR 4 deleted both refusal classes:
  # fog's boot-order write is generation-aware and the attach step carries
  # the UEFI certificate template under Secure Boot — the rides are pinned
  # HERE so the refusals cannot quietly come back.
  test 'iso_attach rides a generation 1 machine: fog branches to the BIOS order inside the script' do
    cr, fog = build_cr(FogBootdisk.new, generation: :BIOS)

    assert cr.iso_attach('host.example.com.iso', UUID, storage_id: 'C:\VMs')
    assert(fog.calls.any? { |c| c.first == :attach_vm_boot_dvd })
  end

  test 'iso_attach switches the certificate-authority template on a machine reporting Secure Boot' do
    cr, fog = build_cr(FogBootdisk.new, sb: true)

    assert cr.iso_attach('host.example.com.iso', UUID, storage_id: 'C:\VMs')
    attach = fog.calls.find { |c| c.first == :attach_vm_boot_dvd }
    assert_not_nil attach
    assert_equal 'MicrosoftUEFICertificateAuthority', attach[3],
                 'the generated shim boots under the certificate-authority template, not the default'
  end

  test 'iso_upload runs on the same Secure Boot machine one step earlier' do
    iso = make_iso(Dir.mktmpdir('bd-iso'))
    cr, fog = build_cr(FogBootdisk.new, sb: true)

    assert_equal File.size(iso), cr.iso_upload(iso, UUID, storage_id: 'C:\VMs')
    assert(fog.calls.any? { |c| c.first == :fetch_url_to_path })
  end

  test 'iso_attach on a clustered CR writes through the client of the node that holds the machine' do
    owner = FogBootdisk.new(host_name: 'NODE2')
    owner.refuses_foreign_hosts!
    endpoint = FogBootdisk.new
    endpoint.refuses_foreign_hosts!
    machine = MachineStub.new(UUID, computer_name: 'NODE2', service: owner)
    cr, = build_cr(endpoint, machine: machine, cluster: Object.new, serves: false)

    assert cr.iso_attach('host.example.com.iso', UUID, storage_id: 'C:\VMs')
    attach = owner.calls.find { |c| c.first == :attach_vm_boot_dvd }
    assert_not_nil attach, 'the media mount and reorder ride the holding nodes client together'
    assert_equal 'NODE2', attach[4][:computer_name]
    assert_empty endpoint.calls
    assert_equal 'node2', cr.cluster_route_identity(UUID),
                 'a clustered attach just proved this node serves the machine: power requests ' \
                 'after the ride reach it without the endpoint-read dead end (stored canonical ' \
                 'lower, the same case the warm route stores)'
  end

  # ---- blank storage: the machines own placement -------------------------------

  # foreman_bootdisk reads iso_upload_storage off compute_attributes, which a
  # UI create without the selector (or a rebuild whose hash got replaced)
  # leaves nil. A nil no longer refuses: the ride derives the machines own
  # placement root and the build proceeds with zero operator steps.
  test 'iso_upload with a blank storage id rides the cluster shared volume the machine sits on' do
    iso = make_iso(Dir.mktmpdir('bd-iso'))
    machine = MachineStub.new(UUID, path: 'C:\ClusterStorage\Volume1\web1\web1.xml')
    cr, fog = build_cr(FogBootdisk.new, machine: machine)

    assert_equal File.size(iso), cr.iso_upload(iso, UUID, storage_id: nil)
    pull = fog.calls.find { |c| c.first == :fetch_url_to_path }
    assert_equal 'C:\ClusterStorage\Volume1\host.example.com.iso', pull[2]
  end

  test 'a Volume10 machine never rides the Volume1 root: the match is separator-bounded' do
    iso = make_iso(Dir.mktmpdir('bd-iso'))
    machine = MachineStub.new(UUID, path: 'C:\ClusterStorage\Volume10\web1\web1.xml')
    cr, fog = build_cr(FogBootdisk.new, machine: machine,
                                        roots: ['C:\VMs', 'C:\ClusterStorage\Volume1', 'C:\ClusterStorage\Volume10'])

    cr.iso_upload(iso, UUID)
    pull = fog.calls.find { |c| c.first == :fetch_url_to_path }
    assert pull[2].start_with?('C:\ClusterStorage\Volume10\\'), pull[2]
  end

  test 'a machine under no reported root rides the endpoint default VM path' do
    iso = make_iso(Dir.mktmpdir('bd-iso'))
    cr, fog = build_cr(FogBootdisk.new)
    cr.stubs(:hypervisor).returns(stub(virtual_machine_path: 'C:\VMs'))

    cr.iso_upload(iso, UUID, storage_id: '')
    pull = fog.calls.find { |c| c.first == :fetch_url_to_path }
    assert pull[2].start_with?('C:\VMs\\'), pull[2]
  end

  test 'blank storage with nothing derivable refuses naming every fact it looked at, before any byte' do
    iso = make_iso(Dir.mktmpdir('bd-iso'))
    machine = MachineStub.new(UUID, path: 'D:\Elsewhere\web1\web1.xml')
    cr, fog = build_cr(FogBootdisk.new, machine: machine)
    cr.stubs(:hypervisor).returns(stub(virtual_machine_path: 'D:\Elsewhere'))

    error = assert_raises(ArgumentError) { cr.iso_upload(iso, UUID) }
    assert_includes error.message, 'D:\Elsewhere\web1\web1.xml'.inspect
    assert_includes error.message, 'C:\ClusterStorage\Volume1'.inspect
    assert_empty fog.calls
    assert_empty Dir.children(@served), 'a refused ride stages nothing'
  end

  test 'iso_attach with a blank storage id rides the same placement root' do
    machine = MachineStub.new(UUID, path: 'C:\ClusterStorage\Volume1\web1\web1.xml')
    cr, fog = build_cr(FogBootdisk.new, machine: machine)

    assert cr.iso_attach('host.example.com.iso', UUID)
    attach = fog.calls.find { |c| c.first == :attach_vm_boot_dvd }
    assert_equal 'C:\ClusterStorage\Volume1\host.example.com.iso', attach[2]
  end

  # ---- async transfer (the wide-link fallback) -------------------------------------

  # The setup catch-all answers every Setting with the pull URL, whose
  # to_i is 0: async is dormant suite-wide. These tests raise the threshold.
  def async_threshold(mb)
    Setting.stubs(:[]).with(:hyperv_bootdisk_async_pull_mb).returns(mb)
    Rails.cache.delete(TICKET_KEY)
  end

  def make_big_iso(dir)
    make_iso(dir, bytes: 'x' * 2_000_000)
  end

  test 'an ISO over the threshold stages, hands the ride to a task, and no shell leaves the plugin' do
    async_threshold(1)
    iso = make_big_iso(Dir.mktmpdir('bd-iso'))
    cr, fog = build_cr(FogBootdisk.new)

    ForemanTasks.expects(:async_task).with do |klass, cr_id, key|
      klass == ForemanHyperv::BootdiskPull && key == TICKET_KEY && cr_id == cr.id
    end.returns(stub(id: 'ep-1'))

    assert_equal 2_000_000, cr.iso_upload(iso, UUID, storage_id: 'C:\VMs')
    assert_empty fog.calls, 'the multi-minute pull lives in the task, not in the build queue'
    ticket = Rails.cache.read(TICKET_KEY)
    assert_equal 2_000_000, ticket[:bytes]
    assert_equal 'C:\VMs\host.example.com.iso', ticket[:target]
    assert_includes Dir.children(@served), "#{ticket[:nonce]}.iso", 'the staged bytes belong to the task now'
  end

  test 'a dispatch that cannot reach the scheduler pulls inline and releases the claim' do
    async_threshold(1)
    iso = make_big_iso(Dir.mktmpdir('bd-iso'))
    cr, fog = build_cr(FogBootdisk.new)

    ForemanTasks.stubs(:async_task).raises(RuntimeError, 'the scheduler is unreachable')

    assert_equal 2_000_000, cr.iso_upload(iso, UUID, storage_id: 'C:\VMs')
    refute_empty fog.calls.select { |c| c.first == :fetch_url_to_path }, 'the fallback rides the inline pull'
    assert_nil Rails.cache.read(TICKET_KEY)
    assert_empty Dir.children(@served)
  end

  test 'a threshold of zero, the shipped always-sync answer, pulls inline regardless of size' do
    async_threshold(0)
    iso = make_big_iso(Dir.mktmpdir('bd-iso'))
    cr, fog = build_cr(FogBootdisk.new)

    ForemanTasks.expects(:async_task).never

    assert_equal 2_000_000, cr.iso_upload(iso, UUID, storage_id: 'C:\VMs')
    refute_empty(fog.calls.select { |c| c.first == :fetch_url_to_path })
  end

  test 'attach, detach and delete under a live claim answer true and touch no endpoint' do
    cr, fog = build_cr(FogBootdisk.new)
    Rails.cache.write(TICKET_KEY, { vm_id: UUID }, expires_in: 60)

    assert cr.iso_attach('host.example.com.iso', UUID, storage_id: 'C:\VMs')
    assert cr.iso_detach(UUID)
    assert cr.iso_delete('host.example.com.iso', UUID)

    assert_empty fog.calls, 'the transfer owns the ride; the queue steps stand down'
  ensure
    Rails.cache.delete(TICKET_KEY)
  end

  test 'a power step under a live claim marks the ride instead of booting a media-less machine' do
    cr, fog = build_cr(FogBootdisk.new)
    Rails.cache.write(TICKET_KEY, { vm_id: UUID }, expires_in: 60)

    assert_equal true, cr.start_vm(UUID)

    assert Rails.cache.read(POWER_KEY), 'the task answers for the power-on'
    assert_nil Rails.cache.read(TICKET_KEY)[:power],
               'the mark rides its own key: a read-modify-write of the ticket races the task release'
    assert_empty fog.calls
  end

  # ---- the claim-backed stand-in (PowerManager reads the machine, not the claim) ----

  # Core's PowerManager::Virt constructor dials find_vm_by_uuid inside a hard
  # 15-second Timeout (power_manager/virt.rb): on a satellite
  # link the round trip exceeds it and the power request dies before any
  # deferral can be marked. Under a live claim the answer must come from the
  # claim, with zero node traffic.
  test 'a machine read under a live claim answers off from the claim, never dialing' do
    machine = MachineStub.new(UUID, state: :Running)
    cr, fog = build_cr(FogBootdisk.new, machine: machine)
    cr.unstub(:find_vm_by_uuid) # ride these real; build_cr stubs them away
    cr.stubs(:find_real_vm_by_uuid).returns(machine)
    Rails.cache.write(TICKET_KEY, { vm_id: UUID }, expires_in: 60)

    vm = cr.find_vm_by_uuid(UUID)

    assert_equal :Off, vm.state, 'the claim owns power while it lives'
    assert_same vm, vm.reload
    refute_predicate vm, :nil?
    assert_empty fog.calls, 'no WinRM round trip on the answer PathManager budgets'
    assert_nil machine.starts
  end

  test 'a power-on through the stand-in under a live claim marks the deferral' do
    machine = MachineStub.new(UUID)
    cr, fog = build_cr(FogBootdisk.new, machine: machine)
    cr.unstub(:find_vm_by_uuid)
    cr.stubs(:find_real_vm_by_uuid).returns(machine)
    Rails.cache.write(TICKET_KEY, { vm_id: UUID }, expires_in: 60)

    assert_equal true, cr.find_vm_by_uuid(UUID).start

    assert Rails.cache.read(POWER_KEY), 'PowerManager reaches the deferral through the stand-in'
    assert_nil machine.starts, 'a media-less boot waits for the ride to attach'
    assert_empty fog.calls
  end

  test 'a destroy through the stand-in forwards keyword arguments as keywords' do
    machine = MachineStub.new(UUID)
    cr, = build_cr(FogBootdisk.new, machine: machine)
    cr.unstub(:find_vm_by_uuid)
    cr.stubs(:find_real_vm_by_uuid).returns(machine)
    Rails.cache.write(TICKET_KEY, { vm_id: UUID }, expires_in: 60)

    assert_equal true, cr.find_vm_by_uuid(UUID).teardown(delete_vhd_paths: ['C:\vhd1.vhdx'], underlying: true)

    assert_equal [{ delete_vhd_paths: ['C:\vhd1.vhdx'], underlying: true, remove_cluster_role: false }],
                 machine.teardowns,
                 'fog teardown accepts only keywords; a stand-in that folds them into a ' \
                 'positional hash dies mid-destroy as ArgumentError'
  end

  test 'the stand-in hands every other read to the real machine' do
    machine = MachineStub.new(UUID)
    cr, = build_cr(FogBootdisk.new, machine: machine)
    cr.unstub(:find_vm_by_uuid)
    cr.stubs(:find_real_vm_by_uuid).returns(machine)
    Rails.cache.write(TICKET_KEY, { vm_id: UUID }, expires_in: 60)

    vm = cr.find_vm_by_uuid(UUID)

    assert_equal 'NODE1', vm.computer_name
    assert_equal machine.id, vm.id
    assert vm.respond_to?(:computer_name)
    refute vm.respond_to?(:no_such_method_at_all)
  end

  test 'a released claim answers power off the node again' do
    machine = MachineStub.new(UUID, state: :Running)
    cr, = build_cr(FogBootdisk.new, machine: machine)
    cr.unstub(:find_vm_by_uuid)
    cr.stubs(:find_real_vm_by_uuid).returns(machine)

    assert_equal :Running, cr.find_vm_by_uuid(UUID).state
  end

  test 'a power step whose claim is released mid-write powers on itself rather than stay off' do
    machine = MachineStub.new(UUID)
    cr, fog = build_cr(FogBootdisk.new, machine: machine)
    Rails.cache.write(TICKET_KEY, { vm_id: UUID }, expires_in: 60)
    # The race: the claim is live at the gate read and gone at the
    # re-check after the mark — the task released the ride in between, and
    # a mark left on a released ticket boots nobody.
    original_read = Rails.cache.method(:read)
    reads = 0
    Rails.cache.define_singleton_method(:read) do |key, options = nil|
      reads += 1
      reads == 1 ? original_read.call(key, options) : nil
    end

    assert_equal true, cr.start_vm(UUID)

    assert_equal 1, machine.starts, 'a mark no task can ever read must fall through to the real start'
    assert_nil original_read.call(POWER_KEY), 'the orphaned mark is cleaned before the fall-through'
    assert_empty fog.calls
  ensure
    Rails.cache.define_singleton_method(:read, original_read) if original_read
    Rails.cache.delete(TICKET_KEY)
    Rails.cache.delete(POWER_KEY)
  end

  test 'a power step with an unsafe deferral raises OperationRefused' do
    cr, fog = build_cr(FogBootdisk.new)
    cr.bootdisk_ride.stubs(:defer_power).returns(:unsafe)

    error = assert_raises(ForemanHyperv::OperationRefused) { cr.start_vm(UUID) }
    assert_includes error.message, 'could not record deferred power-on'
    assert_empty fog.calls, 'no fog call should be made when the deferral is unsafe'
  end

  test 'a power step with no claim runs the compute resources own start' do
    machine = MachineStub.new(UUID)
    cr, = build_cr(FogBootdisk.new, machine: machine)

    cr.start_vm(UUID)

    assert_equal 1, machine.starts
  end

  test 'the task finishes the ride and powers on only what the deferred step asked for' do
    iso = make_iso(Dir.mktmpdir('bd-iso'))
    staged = ForemanHyperv::BootdiskTransfer.stage(iso, machine: UUID)
    machine = MachineStub.new(UUID)
    cr, fog = build_cr(FogBootdisk.new, machine: machine)
    Rails.cache.write(TICKET_KEY, { vm_id: UUID, url: staged.url, nonce: staged.nonce,
                                    sha256: staged.sha256, bytes: staged.bytes,
                                    target: 'C:\VMs\host.example.com.iso', root: 'C:\VMs',
                                    node: 'NODE1' }, expires_in: 60)
    # The deferred power step answers through its own mark (start_vm's write)
    # — the ticket has never carried a power intent.
    Rails.cache.write(POWER_KEY, true, expires_in: 60)

    assert cr.bootdisk_finish_pull(TICKET_KEY)

    pull = fog.calls.find { |c| c.first == :fetch_url_to_path }
    assert_equal [staged.url, 'C:\VMs\host.example.com.iso', staged.sha256, staged.bytes], pull[1..4]
    assert_equal 'NODE1', pull[5][:computer_name], 'the pull rides the holding node like the sync path'
    attach = fog.calls.find { |c| c.first == :attach_vm_boot_dvd }
    assert_equal 'C:\VMs\host.example.com.iso', attach[2]
    assert_equal 1, machine.starts, 'the deferred power step lands after the attach'
    assert_nil Rails.cache.read(TICKET_KEY), 'the claim is released under the finished ride'
    assert_empty Dir.children(@served), 'the pull consumed the staged bytes: a successful ride discards them too'
  end

  test 'the pull names the node the machine reports now, not the one the ticket recorded' do
    stage_ticket # the ticket recorded NODE1 when the bytes were staged
    machine = MachineStub.new(UUID, computer_name: 'NODE2')
    fog = FogBootdisk.new
    cr, = build_cr(fog, machine: machine)

    assert cr.bootdisk_finish_pull(TICKET_KEY)

    pull = fog.calls.find { |c| c.first == :fetch_url_to_path }
    assert_equal 'NODE2', pull[5][:computer_name],
                 'a machine that migrated between staging and the pull must pull through its owner'
  end

  test 'a task whose pull came up short discards the staged bytes and releases the claim' do
    stage_ticket
    fog = FogBootdisk.new
    fog.fetch_answer = 3
    cr, = build_cr(fog)

    assert_raises(ForemanHyperv::OperationRefused) { cr.bootdisk_finish_pull(TICKET_KEY) }

    assert_empty Dir.children(@served), 'the single-use nonce is spent even on the failure'
    assert_nil Rails.cache.read(TICKET_KEY),
               'a claim the task will never finish must not stand the later steps down until its TTL expires'
    assert_nil Rails.cache.read(POWER_KEY)
    assert fog.calls.none? { |c| c.first == :attach_vm_boot_dvd }, 'nothing is mounted under a short pull'
  end

  # ---- the deferred power-on races the pull (the ride's own keys) --------------------

  test 'a power step that lands mid-pull still powers the machine once the pull finishes' do
    stage_ticket # NO power mark yet: the step arrives WHILE the bytes move
    machine = MachineStub.new(UUID)
    fog = FogBootdisk.new
    cr, = build_cr(fog, machine: machine)
    fog.on_fetch = lambda do
      # Core's power step running concurrently with the task's pull: the
      # ticket this task read at entry is already stale, so a mark written
      # into it would be read back nowhere.
      assert_equal true, cr.start_vm(UUID)
      assert_equal 0, machine.starts.to_i, 'the step defers: booting now boots with no media mounted'
    end

    assert cr.bootdisk_finish_pull(TICKET_KEY)

    assert_equal 1, machine.starts, 'the task answers for the mark its own pull wrote'
    assert_nil Rails.cache.read(TICKET_KEY), 'the finished ride releases its claim'
    assert_nil Rails.cache.read(POWER_KEY), 'and the mark is spent, never a future ride pre-answered'
  end

  test 'a pull that raises in transport discards the bytes, releases the claim, and clears the mark' do
    stage_ticket
    machine = MachineStub.new(UUID)
    fog = FogBootdisk.new
    fog.raise_fetch = true
    fog.on_fetch = -> { Rails.cache.write(POWER_KEY, true, expires_in: 60) }
    cr, = build_cr(fog, machine: machine)

    assert_raises(Fog::Hyperv::Errors::PSError) { cr.bootdisk_finish_pull(TICKET_KEY) }

    assert_empty Dir.children(@served)
    assert_nil Rails.cache.read(TICKET_KEY), 'a failed pull must not strand the claim: attach, power, ' \
                                             'detach and delete would answer no-op until the TTL expires'
    assert_nil Rails.cache.read(POWER_KEY),
               'the deferred power intent leaves with the claim: a failed ride abandons it, ' \
               'and the build power step re-runs on retry'
    assert_equal 0, machine.starts.to_i, 'the machine stays off for the operator to retry the build'
  end

  test 'the released claim and spent mark leave the next attach and power step running for real' do
    fog = FogBootdisk.new
    fog.fetch_answer = 3
    machine = MachineStub.new(UUID)
    cr, = build_cr(fog, machine: machine)
    stage_ticket

    assert_raises(ForemanHyperv::OperationRefused) { cr.bootdisk_finish_pull(TICKET_KEY) }
    fog.calls.clear

    assert cr.iso_attach('host.example.com.iso', UUID, storage_id: 'C:\VMs')
    assert cr.start_vm(UUID)

    assert(fog.calls.any? { |c| c.first == :attach_vm_boot_dvd }, 'the attach is no longer stood down')
    assert_equal 1, machine.starts, 'and the power step is no longer deferred to a task that is gone'
  end

  test 'a finish whose machine answers nothing cleans ticket, mark and bytes before any pull' do
    stage_ticket
    fog = FogBootdisk.new
    cr, = build_cr(fog, machine: nil)

    error = assert_raises(ForemanHyperv::OperationRefused) { cr.bootdisk_finish_pull(TICKET_KEY) }

    assert_includes error.message, UUID
    assert_empty fog.calls, 'no byte moves for a machine that does not answer'
    assert_empty Dir.children(@served), 'the single-use staged bytes are released with the refusal'
    assert_nil Rails.cache.read(TICKET_KEY)
    assert_nil Rails.cache.read(POWER_KEY)
  end

  test 'a new ride claims a clean power slate' do
    async_threshold(1)
    iso = make_big_iso(Dir.mktmpdir('bd-iso'))
    cr, = build_cr(FogBootdisk.new)
    ForemanTasks.stubs(:async_task).returns(stub(id: 'ep-1'))
    # A mark an earlier ride never spent must not boot THIS build early.
    Rails.cache.write(POWER_KEY, true, expires_in: 60)

    assert_equal 2_000_000, cr.iso_upload(iso, UUID, storage_id: 'C:\VMs')

    assert_nil Rails.cache.read(POWER_KEY), 'the dispatch clears any stale power mark with the new claim'
  ensure
    Rails.cache.delete(TICKET_KEY)
  end

  test 'a retried task under an already-released claim refuses — it transferred and attached nothing' do
    cr, fog = build_cr(FogBootdisk.new)
    Rails.cache.delete(TICKET_KEY)

    error = assert_raises(ForemanHyperv::OperationRefused) { cr.bootdisk_finish_pull(TICKET_KEY) }

    assert_includes error.message, 'claim expired or was retired'
    assert_empty fog.calls
  end

  # run_flow is a flow TREE of atoms over the plan's step table (dynflow
  # 2.x: Flows::Atom#step_id -> ExecutionPlan#steps), not an array of steps.
  def run_steps(plan)
    atoms = []
    collect = lambda do |flow|
      if flow.is_a?(Dynflow::Flows::AbstractComposed)
        flow.flows.each { |child| collect.call(child) }
      elsif flow.is_a?(Dynflow::Flows::Atom)
        atoms << flow
      end
    end
    collect.call(plan.run_flow)
    atoms.map { |atom| plan.steps[atom.step_id] }.grep(Dynflow::ExecutionPlan::Steps::RunStep)
  end

  test 'the dispatched task rides a real plan: run executes the transfer' do
    finished = []
    compute = Object.new
    compute.define_singleton_method(:bootdisk_finish_pull) do |key, claim_token = nil|
      finished << [key, claim_token]
      true
    end
    ::ComputeResource.stubs(:unscoped).returns(stub(find: compute))
    ForemanHyperv::ClientRegistry.stubs(:close_all)

    task = ForemanTasks.async_task(ForemanHyperv::BootdiskPull, 7, 'TK-9')
    ep = ForemanTasks.dynflow.world.persistence.load_execution_plan(task.external_id)

    # Live truth: a plan() that only stores input leaves meta steps alone —
    # the task "succeeded" in milliseconds and transferred nothing. The plan
    # must SCHEDULE run (plan_self) and the dispatched run must reach the CR.
    assert run_steps(ep).any?,
           'the execution plan carries no run step: the ride is vacuous'
    # dynflow 2.x: ExecutionPlan#state (Stateful) and #result answer with
    # plain symbols — the 1.x ep.result.state/ep.result.result objects are
    # gone (a `state' call on the symbol answer raises NoMethodError).
    assert_equal :stopped, ep.state
    assert_equal :success, ep.result
    assert_equal [['TK-9', nil]], finished

    task = ForemanTasks.async_task(ForemanHyperv::BootdiskPull, 7, 'TK-10', 'claim-10')
    ep = ForemanTasks.dynflow.world.persistence.load_execution_plan(task.external_id)
    assert run_steps(ep).any?, 'the token-bearing task must also schedule its run step'
    assert_equal :success, ep.result
    assert_equal [['TK-9', nil], %w[TK-10 claim-10]], finished
  end

  # ---- light media (the small config image) ----------------------------------------

  def light_host(attrs = {})
    host = Host::Managed.new(name: 'light.example.com', provision_method: 'bootdisk')
    host.compute_attributes = attrs
    host.stubs(:provider).returns('Hyper-V')
    host
  end

  test 'the media mode is full unless bootdisk_mode explicitly says light' do
    assert_equal 'full', light_host({}).bootdisk_media_mode
    assert_equal 'full', light_host('generation' => '1').bootdisk_media_mode
    assert_equal 'full', light_host('generation' => '2').bootdisk_media_mode
    assert_equal 'full', light_host('foreman_firmware' => 'bios').bootdisk_media_mode
    assert_equal 'full', light_host('foreman_firmware' => 'uefi').bootdisk_media_mode
    assert_equal 'full', light_host('foreman_firmware' => 'uefi_secure_boot').bootdisk_media_mode
    assert_equal 'full', light_host('bootdisk_mode' => 'full').bootdisk_media_mode
    assert_equal 'light', light_host('bootdisk_mode' => 'light').bootdisk_media_mode
    assert_equal 'light', light_host('generation' => '1', 'bootdisk_mode' => 'light').bootdisk_media_mode
    assert_equal 'light', light_host('generation' => '2', 'bootdisk_mode' => 'light').bootdisk_media_mode
  end

  # Mocha hands an implementation block the CALLER arguments but not the
  # callers block, and ISOGenerator.generate delivers its image through
  # exactly that block, so the generator is captured with an alias chain
  # that restores itself.
  def capture_generate
    calls = []
    singleton = ForemanBootdisk::ISOGenerator.singleton_class
    singleton.send(:alias_method, :__hyperv_orig_generate__, :generate)
    singleton.send(:define_method, :generate) do |opts, &blk|
      calls << opts
      blk&.call('/tmp/mock-boot-disk.iso')
    end
    yield calls
  ensure
    singleton.send(:alias_method, :generate, :__hyperv_orig_generate__)
    singleton.send(:remove_method, :__hyperv_orig_generate__)
  end

  test 'the light image renders through the base bootdisk scope and fetches no media files' do
    host = light_host('bootdisk_mode' => 'light')
    host.build = true
    host.stubs(:provisioning_template).returns(stub)
    ForemanBootdisk::ISOGenerator.stubs(:render_template)
                                 .with(host, :PXELinux, ForemanBootdisk::Scope::Bootdisk).returns('cfg')
    ForemanBootdisk::ISOGenerator.stubs(:render_template)
                                 .with(host, :PXEGrub2, ForemanBootdisk::Scope::Bootdisk).returns('cfg')
    FileUtils.stubs(:mv).with('/tmp/mock-boot-disk.iso', host.bootdisk_isofile)

    capture_generate do |calls|
      host.bootdisk_generate_iso_image

      assert_equal 1, calls.size
      assert_equal 'cfg', calls[0][:isolinux]
      assert_equal 'cfg', calls[0][:grub]
      assert_nil calls[0][:files], 'no kernel and no initrd inside: that is what makes the image small'
    end
  end

  test 'a full-mode image rides the gems own generator untouched' do
    host = light_host('bootdisk_mode' => 'full')
    host.stubs(:bootdisk_template_render).returns('ipxe script')
    FileUtils.stubs(:mv).with('/tmp/mock-boot-disk.iso', host.bootdisk_isofile)

    capture_generate do |calls|
      host.bootdisk_generate_iso_image

      assert_equal 'ipxe script', calls[0][:ipxe], 'the gems own branch, verbatim'
    end
  end

  test 'a non-Hyper-V host never reaches the light branch: the gems generator answers it' do
    host = Host::Managed.new(name: 'kvm.example.com', provision_method: 'bootdisk')
    host.stubs(:provider).returns('Libvirt')
    host.stubs(:bootdisk_template_render).returns('ipxe script')
    FileUtils.stubs(:mv).with('/tmp/mock-boot-disk.iso', host.bootdisk_isofile)

    capture_generate do |calls|
      host.bootdisk_generate_iso_image

      assert_equal 'ipxe script', calls[0][:ipxe]
    end
  end

  test 'iso_attach refuses a path-shaped or traversing name with ArgumentError' do
    cr, fog = build_cr(FogBootdisk.new)

    assert_raises(ArgumentError) { cr.iso_attach('sub\host.iso', UUID, storage_id: 'C:\VMs') }
    assert_raises(ArgumentError) { cr.iso_attach('sub/host.iso', UUID, storage_id: 'C:\VMs') }
    assert_raises(ArgumentError) { cr.iso_attach('..', UUID, storage_id: 'C:\VMs') }
    assert_empty fog.calls
  end

  test 'iso_attach refuses a storage the host never reported before any fog call' do
    cr, fog = build_cr(FogBootdisk.new)

    error = assert_raises(ArgumentError) { cr.iso_attach('host.example.com.iso', UUID, storage_id: 'D:\SomewhereElse') }
    assert_includes error.message, 'D:\SomewhereElse'.inspect
    assert_includes error.message, 'Nothing was attached.'
    assert_includes error.message, 'C:\ClusterStorage\Volume1'.inspect
    assert_empty fog.calls
  end

  test 'iso_attach refuses missing inputs with ArgumentError and touches nothing' do
    cr, fog = build_cr(FogBootdisk.new)

    assert_raises(ArgumentError) { cr.iso_attach('', UUID, storage_id: 'C:\VMs') }
    assert_raises(ArgumentError) { cr.iso_attach('x.iso', '', storage_id: 'C:\VMs') }
    assert_raises(ArgumentError) { cr.iso_attach('x.iso', UUID, storage_id: nil) }
    assert_empty fog.calls
  end

  # ---- iso_detach ---------------------------------------------------------------
  #
  # after_build semantics: the answer runs INSIDE the
  # /unattended/built save and core fails the whole save on false — the host
  # would sit in build mode with a live token forever. Detach runs for EVERY
  # build, bootdisk or not, so "nothing to do" and "the host refused" are both
  # logged, never a failed save.

  test 'iso_detach ejects the media the drive is holding and answers true' do
    fog = FogBootdisk.new(dvd_rows: { id: 'dvd-1', vm_id: UUID, path: 'C:\VMs\host.example.com.iso' })
    cr, = build_cr(fog)

    assert_equal true, cr.iso_detach(UUID)
    assert_includes fog.calls, [:eject_vm_dvd_drive, 'dvd-1', UUID]
  end

  test 'iso_detach ejects through the client the machine was read through when the VM moved off the endpoint' do
    # the contract (review F4): the machine is built on this endpoint and
    # live-migrates before /unattended/built. find_vm_by_uuid reads it
    # through vm_from_cluster_owner — the OWNER node's client — and fog's
    # exact-host gate  refuses any request carrying another node's
    # computer_name on the wrong client. Over the endpoint client the read
    # died, the death folded into this step's answer-true rescue, and the
    # bootdisk stayed mounted: iso_delete failed on the locked ISO and every
    # later reboot booted the disk again. Both clients here carry the gate,
    # so a request dialed on the wrong one cannot even be recorded.
    owner = FogBootdisk.new(dvd_rows: { id: 'dvd-1', vm_id: UUID, path: 'C:\VMs\host.example.com.iso' },
                            host_name: 'NODE2')
    owner.refuses_foreign_hosts!
    endpoint = FogBootdisk.new
    endpoint.refuses_foreign_hosts!
    machine = MachineStub.new(UUID, computer_name: 'NODE2', service: owner)
    cr, = build_cr(endpoint, machine: machine)

    assert_equal true, cr.iso_detach(UUID)
    assert_includes owner.calls, [:get_vm_dvd_drive, UUID],
                    'the drive read rides the client that can speak to the node'
    assert_includes owner.calls, [:eject_vm_dvd_drive, 'dvd-1', UUID]
    assert_empty endpoint.calls,
                 'the endpoint client never dials another node for a machine it no longer sees'
  end

  test 'iso_detach falls back to the endpoint client for a machine that carries no service at all' do
    # The belt: a fog model always carries the client it was read through;
    # something that carries none can only have been read through the
    # endpoint, so the endpoint client is the honest carrier. Passes on the
    # base too — it pins the boundary of the fix, not its absence.
    fog = FogBootdisk.new(dvd_rows: { id: 'dvd-1', vm_id: UUID, path: 'C:\VMs\host.example.com.iso' })
    machine = MachineStub.new(UUID)
    machine.singleton_class.send(:undef_method, :service)
    cr, = build_cr(fog, machine: machine)

    assert_equal true, cr.iso_detach(UUID)
    assert_includes fog.calls, [:eject_vm_dvd_drive, 'dvd-1', UUID]
  end

  test 'iso_detach answers TRUE (not false) when nothing is in any drive — false would fail the built save' do
    cr, fog = build_cr(FogBootdisk.new)

    assert_equal true, cr.iso_detach(UUID)
    assert_not(fog.calls.any? { |c| c.first == :eject_vm_dvd_drive })
  end

  test 'iso_detach answers TRUE when the host refuses the eject, and the refusal is logged not raised' do
    fog = FogBootdisk.new(dvd_rows: { id: 'dvd-1', vm_id: UUID, path: 'C:\VMs\host.example.com.iso' })
    fog.raise_eject = true
    cr, = build_cr(fog)
    cr.stubs(:logger).returns(stub(warn: nil, info: nil, debug: nil, error: nil))

    assert_nothing_raised { assert_equal true, cr.iso_detach(UUID) }
  end

  test 'iso_detach refuses a blank uuid before any fog call' do
    cr, fog = build_cr(FogBootdisk.new)

    assert_raises(ArgumentError) { cr.iso_detach('') }
    assert_empty fog.calls
  end

  # The eject is proven, not hoped for: fog answers the drive row AFTER the
  # eject, and a Path surviving in it means the disc is still in the drive and
  # still first in boot order — an operator fact, logged at error whatever the
  # caller's answer-true contract needs.

  test 'an eject whose drive still reads a path is an error line, never an ejected line' do
    fog = FogBootdisk.new(dvd_rows: { id: 'dvd-1', vm_id: UUID, path: 'C:\VMs\host.example.com.iso' })
    fog.eject_answer = { 'id' => 'dvd-1', 'path' => 'C:\VMs\host.example.com.iso' }
    cr, = build_cr(fog)
    log = LogCapture.new
    cr.stubs(:logger).returns(log)

    assert_equal true, cr.iso_detach(UUID)

    assert(log.lines.any? { |line| line.include?('still reads') && line.start_with?('Hyperv test-cr:') },
           "the surviving disc is an error naming the machine, got: #{log.lines.inspect}")
    assert(log.lines.none? { |line| line.match?(/ iso_detach ejected /) },
           'the eject did NOT happen: no line may claim it did (the error line itself ' \
           'says the disc stays there "until ejected" — the success line is what must be absent)')
  end

  test 'an eject that answers an emptied drive logs the ejected line' do
    fog = FogBootdisk.new(dvd_rows: { id: 'dvd-1', vm_id: UUID, path: 'C:\VMs\host.example.com.iso' })
    fog.eject_answer = { 'id' => 'dvd-1', 'path' => nil }
    cr, = build_cr(fog)
    log = LogCapture.new
    cr.stubs(:logger).returns(log)

    assert_equal true, cr.iso_detach(UUID)

    assert(log.lines.any? { |line| line.include?('ejected C:\VMs\host.example.com.iso') })
    assert(log.lines.none? { |line| line.include?('still reads') })
  end

  test 'an eject that answers no re-read at all is no proof, and the step warns instead of claiming success' do
    fog = FogBootdisk.new(dvd_rows: { id: 'dvd-1', vm_id: UUID, path: 'C:\VMs\host.example.com.iso' })
    fog.eject_answer = nil
    cr, = build_cr(fog)
    log = LogCapture.new
    cr.stubs(:logger).returns(log)

    assert_equal true, cr.iso_detach(UUID)

    assert(log.lines.any? { |line| line.include?('no re-read') && line.start_with?('Hyperv test-cr:') },
           "the unproven eject is warned, got: #{log.lines.inspect}")
    assert(log.lines.none? { |line| line.match?(/ iso_detach ejected /) },
           'a nil answer proves nothing, so the success line must be absent')
  end

  test 'the attach records the exact host path the eject will look for' do
    cr, = build_cr(FogBootdisk.new)

    cr.iso_attach('host.example.com.iso', UUID, storage_id: 'C:\VMs')

    assert_equal 'C:\VMs\host.example.com.iso', cr.bootdisk_ride.read_attach_path(UUID)
  end

  test 'iso_detach ejects only the drive holding the path the attach recorded' do
    fog = FogBootdisk.new(dvd_rows: [{ id: 'dvd-1', vm_id: UUID, path: 'C:\VMs\host.example.com.iso' },
                                     { id: 'dvd-2', vm_id: UUID, path: 'C:\ISO\drivers.iso' }])
    cr, = build_cr(fog)
    Rails.cache.write(ATTACH_KEY, 'C:\VMs\host.example.com.iso', expires_in: 60)

    assert_equal true, cr.iso_detach(UUID)

    assert_includes fog.calls, [:eject_vm_dvd_drive, 'dvd-1', UUID], 'the recorded disc is ejected'
    refute(fog.calls.any? { |c| c.first == :eject_vm_dvd_drive && c[1] == 'dvd-2' },
           'the operator media stays')
  end

  test 'iso_detach leaves operator media alone when only that is loaded, and still answers true' do
    fog = FogBootdisk.new(dvd_rows: { id: 'dvd-1', vm_id: UUID, path: 'C:\ISO\drivers.iso' })
    cr, = build_cr(fog)

    assert_equal true, cr.iso_detach(UUID)

    refute(fog.calls.any? { |c| c.first == :eject_vm_dvd_drive }, 'the operator media stays')
  end

  test 'with no recorded path, a bootdisk-shaped name under a reported root is still ejected' do
    fog = FogBootdisk.new(dvd_rows: { id: 'dvd-1', vm_id: UUID,
                                      path: 'C:\ClusterStorage\Volume1\host.example.com.iso' })
    cr, = build_cr(fog)

    assert_equal true, cr.iso_detach(UUID)

    assert_includes fog.calls, [:eject_vm_dvd_drive, 'dvd-1', UUID],
                    'the shape rule is the fallback a cache restart leaves'
  end

  test 'the recorded path matches case-insensitively' do
    fog = FogBootdisk.new(dvd_rows: { id: 'dvd-1', vm_id: UUID, path: 'c:\vms\HOST.example.com.iso' })
    cr, = build_cr(fog)
    Rails.cache.write(ATTACH_KEY, 'C:\VMs\host.example.com.iso', expires_in: 60)

    assert_equal true, cr.iso_detach(UUID)

    assert_includes fog.calls, [:eject_vm_dvd_drive, 'dvd-1', UUID], 'Windows paths are case-equal'
  end

  test 'a record that matches no loaded drive is authoritative — nothing is ejected' do
    fog = FogBootdisk.new(dvd_rows: { id: 'dvd-1', vm_id: UUID, path: 'C:\ISO\drivers.iso' })
    cr, = build_cr(fog)
    Rails.cache.write(ATTACH_KEY, 'C:\VMs\host.example.com.iso', expires_in: 60)

    assert_equal true, cr.iso_detach(UUID)

    refute(fog.calls.any? { |c| c.first == :eject_vm_dvd_drive },
           'the record says the boot disk is elsewhere; operator media is not a substitute')
  end

  test 'an eject that raises is an error line naming the machine, and the answer stays true' do
    fog = FogBootdisk.new(dvd_rows: { id: 'dvd-1', vm_id: UUID, path: 'C:\VMs\host.example.com.iso' })
    fog.raise_eject = true
    cr, = build_cr(fog)
    log = LogCapture.new
    cr.stubs(:logger).returns(log)

    assert_equal true, cr.iso_detach(UUID)

    assert(log.lines.any? { |line| line.include?('could not eject') && line.include?(UUID) },
           "the per-drive error names the machine, got: #{log.lines.inspect}")
    assert(log.lines.none? { |line| line.match?(/ iso_detach ejected /) },
           'the raise must not also produce the success line')
  end

  test 'iso_detach reads drive rows that are models, not only raw hashes' do
    drive = stub('dvd drive', id: 'dvd-1', path: 'C:\VMs\host.example.com.iso')
    fog = FogBootdisk.new(dvd_rows: [drive])
    cr, = build_cr(fog)

    assert_equal true, cr.iso_detach(UUID)

    assert_includes fog.calls, [:eject_vm_dvd_drive, 'dvd-1', UUID],
                    'a model row is as loaded, and as ejectable, as the raw answer it came from'
  end

  # ---- iso_delete ---------------------------------------------------------------
  #
  # Same after_build rule as detach, plus the permanent-wedge case: delete(53)
  # runs AFTER detach(52) already ejected, so it cannot read a path and must
  # sweep the reported roots — and any raise here makes every later built
  # retry fail at 52 with nothing left to eject.

  test 'iso_delete sweeps the basename out of every root the host reported and answers true' do
    fog = FogBootdisk.new(remove_answers: { 'c:\vms\host.example.com.iso' => true })
    cr, = build_cr(fog)

    assert_equal true, cr.iso_delete('/tmp/foreman-d0x/host.example.com.iso', UUID)
    removes = fog.calls.select { |c| c.first == :remove_files }
    assert_equal 1, removes.size, 'one wire call carries the whole sweep of roots'
    swept = removes.flat_map { |_call, targets| targets.map { |t| [t[:path], t[:root]] } }
    assert_equal [['C:\VMs\host.example.com.iso', 'C:\VMs'],
                  ['C:\ClusterStorage\Volume1\host.example.com.iso', 'C:\ClusterStorage\Volume1']], swept
  end

  test 'iso_delete sweeps the node that holds the machine, not the endpoint it was staged from' do
    # The ISO lands on the storage of whichever node staged it; the endpoint's
    # remove_files cannot see a non-endpoint node's disk, so the sweep rides
    # the client the machine was read through and names the node.
    owner = FogBootdisk.new(host_name: 'NODE2')
    owner.refuses_foreign_hosts!
    endpoint = FogBootdisk.new
    endpoint.refuses_foreign_hosts!
    machine = MachineStub.new(UUID, computer_name: 'NODE2', service: owner)
    cr, = build_cr(endpoint, machine: machine)

    assert_equal true, cr.iso_delete('/tmp/foreman-d0x/host.example.com.iso', UUID)

    removes = owner.calls.select { |c| c.first == :remove_files }
    assert_equal 1, removes.size, 'one wire call carries the whole sweep of roots'
    assert_equal 'NODE2', removes.first[2][:computer_name], 'the sweep names the node holding the machine'
    assert_empty endpoint.calls, 'the endpoint client never dials another node for a machine it no longer sees'
  end

  test 'iso_delete falls back to the endpoint sweep when no machine answers, and says so' do
    cr, fog = build_cr(FogBootdisk.new)
    cr.stubs(:find_real_vm_by_uuid).raises(Fog::Errors::NotFound)
    log = LogCapture.new
    cr.stubs(:logger).returns(log)

    assert_equal true, cr.iso_delete('/tmp/foreman-d0x/host.example.com.iso', UUID)

    removes = fog.calls.select { |c| c.first == :remove_files }
    assert_equal 1, removes.size
    assert_nil removes.first[2][:computer_name], 'the endpoint sweep names no node'
    assert(log.lines.any? { |line| line.include?('endpoint sweep') },
           'the fallback is logged, not silent')
  end

  test 'iso_delete answers TRUE when every root was already clean — absence is the common answer, not a failure' do
    cr, = build_cr(FogBootdisk.new)

    assert_equal true, cr.iso_delete('/tmp/foreman-d0x/host.example.com.iso', UUID)
  end

  test 'iso_delete keeps sweeping when one root refuses, and the whole step still answers true' do
    # The refusal rides back as a per-target error in the ONE batched reply:
    # the other roots were swept inside the same call, and the step logs the
    # refusal rather than failing the built save.
    fog = FogBootdisk.new
    fog.raise_remove_paths = ['C:\VMs\host.example.com.iso']
    cr, = build_cr(fog)
    log = LogCapture.new
    cr.stubs(:logger).returns(log)

    assert_equal true, cr.iso_delete('/tmp/foreman-d0x/host.example.com.iso', UUID)
    removes = fog.calls.select { |c| c.first == :remove_files }
    assert_equal 1, removes.size, 'one wire call carries the whole sweep'
    swept = removes.flat_map { |_call, targets| targets.map { |t| t[:path] } }
    assert_includes swept, 'C:\ClusterStorage\Volume1\host.example.com.iso',
                    'one root refusing must not stop the sweep of the rest'
    assert(log.lines.any? { |line| line.include?('could not sweep') },
           "the per-root refusal is logged, got: #{log.lines.inspect}")
  end

  test 'iso_delete answers TRUE and logs when the host reports no roots rather than failing the save' do
    cr, = build_cr(FogBootdisk.new, roots: [])
    cr.stubs(:logger).returns(stub(warn: nil, info: nil, debug: nil, error: nil))

    assert_equal true, cr.iso_delete('/tmp/x/host.example.com.iso', UUID)
  end

  test 'iso_delete answers TRUE on a nil or blank isofile — a raise would fail the built save' do
    cr, fog = build_cr(FogBootdisk.new)
    cr.stubs(:logger).returns(stub(warn: nil, info: nil, debug: nil, error: nil))

    assert_equal true, cr.iso_delete(nil, UUID)
    assert_equal true, cr.iso_delete('', UUID)
    assert_empty fog.calls, 'nothing to sweep means nothing is swept'
  end

  test 'iso_delete refuses a blank uuid or a path-shaped name with ArgumentError' do
    cr, fog = build_cr(FogBootdisk.new)

    assert_raises(ArgumentError) { cr.iso_delete('/tmp/x/host.iso', '') }
    assert_raises(ArgumentError) { cr.iso_delete('.', UUID) }
    assert_empty fog.calls
  end

  # Regression check: iso_delete's local `name = bootdisk_filename!` shadowed
  # ComputeResource#name for the whole method — Ruby binds the bare `name` in
  # every log line to the local, not the method — so the lines printed the ISO
  # basename where the compute resource name belongs, and the outer rescue
  # printed it a second time where the machine id belongs (iso_detach's rescue
  # already answers `for #{vm_id}`). These pin the words in the lines.

  test 'iso_delete log lines name the COMPUTE RESOURCE — the local name shadow printed the basename' do
    fog = FogBootdisk.new(remove_answers: { 'c:\vms\host.example.com.iso' => true })
    cr, = build_cr(fog)
    log = LogCapture.new
    cr.stubs(:logger).returns(log)

    assert_equal true, cr.iso_delete('/tmp/foreman-d0x/host.example.com.iso', UUID)

    assert(log.lines.any? { |line| line.include?('Hyperv test-cr:') },
           "every iso_delete line must open with the compute resource name, got: #{log.lines.inspect}")
    assert(log.lines.none? { |line| line.include?('Hyperv host.example.com.iso:') },
           'the ISO basename in the Hyperv prefix is the shadow: the sweep target lives in the path, ' \
           'the prefix is for the resource the sweep ran against')
  end

  test 'the iso_delete rescue line names the resource and the machine — never the basename twice' do
    cr, = build_cr(FogBootdisk.new)
    log = LogCapture.new
    cr.stubs(:logger).returns(log)
    cr.stubs(:storage_roots).raises(RuntimeError, 'host vanished mid-sweep')

    assert_equal true, cr.iso_delete('/tmp/foreman-d0x/host.example.com.iso', UUID)

    failed = log.lines.grep(/iso_delete for/).first
    assert failed, "the outer rescue must log the failed sweep, got: #{log.lines.inspect}"
    assert_includes failed, 'Hyperv test-cr:',
                    'the prefix names the compute resource, not the swept file'
    assert_includes failed, "for #{UUID}",
                    'iso_detach already names the machine in its rescue line; delete does too'
  end

  test 'the iso_attach stand-down line names the COMPUTE RESOURCE, not the ISO filename' do
    cr, fog = build_cr(FogBootdisk.new)
    log = LogCapture.new
    cr.stubs(:logger).returns(log)
    Rails.cache.write(TICKET_KEY, { vm_id: UUID }, expires_in: 60)

    assert_equal true, cr.iso_attach('host.example.com.iso', UUID, storage_id: 'C:\VMs')

    assert(log.lines.any? { |line| line.include?('Hyperv test-cr:') },
           "the stand-down line must open with the compute resource name, got: #{log.lines.inspect}")
    assert(log.lines.none? { |line| line.include?('Hyperv host.example.com.iso:') },
           'the ISO filename in the Hyperv prefix is the local name shadow at work')
    assert_empty fog.calls
  ensure
    Rails.cache.delete(TICKET_KEY)
  end

  # ---- ticket liveness: a claim is honored only while its task can act ------

  # A crashed or cancelled worker leaves its claim standing until the TTL: every
  # gate reads the claim, so the machine stays attached-but-off to the page and
  # every step answers no-op. The task's own state retires the claim on sight.

  test 'a claim whose task runs answers the ride stand-in to every caller, outside the power window too' do
    stage_ticket
    Rails.cache.write(TASK_KEY, 'ep-live', expires_in: 60)
    fog = FogBootdisk.new
    cr, = build_cr(fog)
    cr.unstub(:find_vm_by_uuid)
    ForemanTasks::Task.stubs(:find_by).with(id: 'ep-live').returns(stub(state: 'running'))
    cr.expects(:find_vm_by_uuid_core).never

    machine = cr.find_vm_by_uuid(UUID)

    assert_kind_of ForemanHyperv::BootdiskRideMachine, machine
    assert_equal :Off, machine.state, 'the ride owns the machine and keeps it off until the media is mounted'
    assert_equal true, machine.start
    assert_equal true, Rails.cache.read(POWER_KEY), 'the power step defers to the live task'
  end

  test 'a claim whose task stopped or paused is retired on sight: keys gone, bytes discarded, real read' do
    %w[stopped paused].each do |state|
      stage_ticket
      Rails.cache.write(POWER_KEY, true, expires_in: 60)
      Rails.cache.write(TASK_KEY, 'ep-dead', expires_in: 60)
      cr, = build_cr(FogBootdisk.new)
      cr.unstub(:find_vm_by_uuid)
      cr.unstub(:find_real_vm_by_uuid) # the retired claim must reach the stubbed core read
      real = MachineStub.new(UUID, state: :Running)
      cr.stubs(:find_vm_by_uuid_core).returns(real)
      ForemanTasks::Task.stubs(:find_by).with(id: 'ep-dead').returns(stub(state: state))

      machine = cr.find_vm_by_uuid(UUID)

      assert_same real, machine,
                  "a #{state} task will never act on this claim again: the finder reads the real machine"
      assert_nil Rails.cache.read(TICKET_KEY)
      assert_nil Rails.cache.read(POWER_KEY)
      assert_nil Rails.cache.read(TASK_KEY)
      assert_empty Dir.children(@served), 'the retired ride discards its staged bytes'
      ForemanTasks::Task.unstub(:find_by)
    end
  end

  test 'a claim with no recorded task id still answers the stand-in: the dispatch may be in flight' do
    stage_ticket
    cr, = build_cr(FogBootdisk.new)
    cr.unstub(:find_vm_by_uuid)

    assert_kind_of ForemanHyperv::BootdiskRideMachine, cr.find_vm_by_uuid(UUID)
  end

  # A deployment without foreman-tasks has no vocabulary for task liveness;
  # the claim is all it has, and reading it must not die on a NameError.
  test 'a deployment without foreman-tasks reads the claim without a NameError' do
    stage_ticket
    Rails.cache.write(TASK_KEY, 'ep-x', expires_in: 60)
    cr, = build_cr(FogBootdisk.new)
    cr.unstub(:find_vm_by_uuid)
    Object.hide_const 'ForemanTasks::Task'

    assert_kind_of ForemanHyperv::BootdiskRideMachine, cr.find_vm_by_uuid(UUID)
  ensure
    Object.show_const 'ForemanTasks::Task'
  end

  test 'the ride stand-in answers its identity without a dial and stops claiming Off once the claim is gone' do
    stage_ticket
    cr, = build_cr(FogBootdisk.new)
    cr.unstub(:find_vm_by_uuid)
    machine = cr.find_vm_by_uuid(UUID)

    assert_equal UUID, machine.id
    assert_equal UUID, machine.identity
    assert_equal :Off, machine.state
    assert_equal false, machine.ready?
    assert_same machine, machine.reload, 'while the ride lives, reload answers itself: no dial, no lie'

    on = MachineStub.new(UUID, state: :Running)
    Rails.cache.delete(TICKET_KEY)
    cr.stubs(:find_real_vm_by_uuid).returns(on)

    assert_equal :Running, machine.state,
                 'a finished ride must not keep reporting the Off it held while it lived'
    assert_equal true, machine.ready?
    assert_same on, machine.reload
  end

  test 'the ride stand-in answers capability checks from the model class without a dial' do
    stage_ticket
    fog = FogBootdisk.new
    cr, = build_cr(fog)
    cr.unstub(:find_vm_by_uuid)
    machine = cr.find_vm_by_uuid(UUID)

    assert_equal true, machine.present?,
                 'present? rides respond_to?(:empty?), which the class answers without the machine'
    assert_equal true, machine.respond_to?(:start)
    assert_equal true, machine.respond_to?(:load_display_summary!)
    assert_equal false, machine.respond_to?(:no_such_method)
    assert_empty fog.calls,
                 'a capability check must never pay the real read the stand-in defers'
  end

  # The writers — save_vm, destroy_vm, the ride's own steps — must never act on
  # a stand-in: a claim decides what READERS see, never what WRITERS write.

  test 'the writers finder reads the machine for real while a ride lives, never the stand-in' do
    stage_ticket
    Rails.cache.write(TASK_KEY, 'ep-live', expires_in: 60)
    cr, = build_cr(FogBootdisk.new)
    real = MachineStub.new(UUID)
    cr.unstub(:find_real_vm_by_uuid) # the writers finder rides the real read down to core
    cr.stubs(:find_vm_by_uuid_core).returns(real)
    ForemanHyperv::BootdiskRideMachine.expects(:new).never

    assert_same real, cr.find_vm_for_change(UUID)
  end

  test 'save_vm asks the writers finder, so a live ride never intercepts a saved change' do
    stage_ticket
    cr, = build_cr(FogBootdisk.new)
    cr.stubs(:validate_placement!)
    cr.expects(:find_vm_for_change).with(UUID).raises(ActiveRecord::RecordNotFound)

    assert_raises(ActiveRecord::RecordNotFound) { cr.save_vm(UUID, { notes: 'x' }) }
  end

  test 'a new ride clears the previous ride power mark and task id even when the dispatch fails' do
    async_threshold(1)
    iso = make_big_iso(Dir.mktmpdir('bd-iso'))
    cr, = build_cr(FogBootdisk.new)
    Rails.cache.write(POWER_KEY, true, expires_in: 60)
    Rails.cache.write(TASK_KEY, 'ep-old', expires_in: 60)
    ForemanTasks.stubs(:async_task).raises(RuntimeError, 'the scheduler is unreachable')

    assert_equal 2_000_000, cr.iso_upload(iso, UUID, storage_id: 'C:\VMs')

    assert_nil Rails.cache.read(TASK_KEY), 'a previous ride task id must never speak for this one'
    assert_nil Rails.cache.read(POWER_KEY)
  end

  test 'the ride records its task id after the dispatch so a stopped task retires the claim' do
    async_threshold(1)
    iso = make_big_iso(Dir.mktmpdir('bd-iso'))
    cr, = build_cr(FogBootdisk.new)
    ForemanTasks.expects(:async_task).returns(stub(id: 'ep-new'))

    cr.iso_upload(iso, UUID, storage_id: 'C:\VMs')

    assert_equal 'ep-new', Rails.cache.read(TASK_KEY)
    assert_not_nil Rails.cache.read(TICKET_KEY), 'recording rides beside the claim, never rewrites it'
  end

  test 'a cache failure while recording the task id keeps the ride: the claim stands and the answer holds' do
    async_threshold(1)
    iso = make_big_iso(Dir.mktmpdir('bd-iso'))
    cr, = build_cr(FogBootdisk.new)
    ForemanTasks.stubs(:async_task).returns(stub(id: 'ep-quiet'))
    original = Rails.cache.method(:write)
    Rails.cache.define_singleton_method(:write) do |key, value, options = nil, &blk|
      raise 'store down' if key.to_s == TASK_KEY

      original.call(key, value, options, &blk)
    end

    assert_equal 2_000_000, cr.iso_upload(iso, UUID, storage_id: 'C:\VMs')

    assert_not_nil Rails.cache.read(TICKET_KEY),
                   'a recording error must never delete the claim: an inline pull beside the running ' \
                   'task would write the same target twice'
    assert_nil Rails.cache.read(TASK_KEY)
  ensure
    Rails.cache.define_singleton_method(:write, original)
  end

  test 'a finish run with no claim left refuses: the ride finished or was retired, and the task must not go green' do
    cr, fog = build_cr(FogBootdisk.new)

    error = assert_raises(ForemanHyperv::OperationRefused) { cr.bootdisk_finish_pull(TICKET_KEY) }

    assert_includes error.message, 'claim expired or was retired'
    assert_empty fog.calls, 'nothing to attach, nothing pulled, nothing discarded'
  end

  test 'a finish whose machine died mid-pull discards the bytes, clears all three keys, and refuses' do
    stage_ticket
    Rails.cache.write(POWER_KEY, true, expires_in: 60)
    Rails.cache.write(TASK_KEY, 'ep-run', expires_in: 60)
    fog = FogBootdisk.new
    cr, = build_cr(fog)
    cr.stubs(:find_real_vm_by_uuid).raises(ActiveRecord::RecordNotFound, 'the machine is gone')

    assert_raises(ForemanHyperv::OperationRefused) { cr.bootdisk_finish_pull(TICKET_KEY) }

    assert_empty Dir.children(@served)
    assert_nil Rails.cache.read(TICKET_KEY)
    assert_nil Rails.cache.read(POWER_KEY)
    assert_nil Rails.cache.read(TASK_KEY), 'the claim, the mark and the task id leave together'
  end

  test 'an attach that fails after the pull still spends the power mark' do
    stage_ticket
    Rails.cache.write(POWER_KEY, true, expires_in: 60)
    machine = MachineStub.new(UUID, state: :Running)
    fog = FogBootdisk.new
    cr, = build_cr(fog, machine: machine)

    assert_raises(ForemanHyperv::OperationRefused) { cr.bootdisk_finish_pull(TICKET_KEY) }

    assert_nil Rails.cache.read(POWER_KEY), 'a mark surviving a failed attach would boot a LATER build early'
    assert_equal 0, machine.starts.to_i
  end

  test 'a failed dispatch releases the exact claim for the next claim' do
    cr, = build_cr(FogBootdisk.new)
    ForemanTasks.stubs(:async_task).returns(nil)

    assert_nil cr.bootdisk_ride.claim(UUID, { vm_id: UUID, nonce: 'failed' })
    ForemanTasks.stubs(:async_task).returns(stub(id: 'ep-new'))
    ticket = cr.bootdisk_ride.claim(UUID, { vm_id: UUID, nonce: 'recovered' })

    refute_nil ticket
    assert_equal 'recovered', Rails.cache.read(ticket.key)[:nonce]
  ensure
    Rails.cache.delete(ticket.key) if ticket
  end

  test 'an expired identity alias falls back to the raw claim' do
    scvmm_id = '2b7d9e01-4c6a-4f88-9d21-0a5c3e7f6b42'
    cr, = build_cr(FogBootdisk.new)
    alias_key = "foreman_hyperv/bootdisk_alias/7/#{UUID}"
    Rails.cache.write(alias_key, scvmm_id)
    Rails.cache.delete(alias_key)
    Rails.cache.write(TICKET_KEY, { vm_id: UUID, nonce: 'raw-after-expiry' })
    Rails.cache.write(TASK_KEY, 'ep-raw')
    ForemanTasks::Task.stubs(:find_by).with(id: 'ep-raw').returns(stub(state: 'running'))

    claimed = cr.live_bootdisk_ticket(UUID)

    refute_nil claimed
    assert_equal UUID, claimed.canonical_id
    assert cr.start_vm(UUID)
    assert Rails.cache.read(POWER_KEY)
  ensure
    Rails.cache.delete(alias_key) if alias_key
  end

  test 'a stopped task does not stand the sweep down; a running one does' do
    stage_ticket
    Rails.cache.write(TASK_KEY, 'ep-gone', expires_in: 60)
    fog = FogBootdisk.new
    cr, = build_cr(fog)
    ForemanTasks::Task.stubs(:find_by).with(id: 'ep-gone').returns(stub(state: 'stopped'))

    assert cr.iso_delete('host.example.com.iso', UUID)

    assert fog.calls.any? { |c| c.first == :remove_files },
           'a retired claim must not stand the post-build sweep down until its TTL expires'

    fog.calls.clear
    stage_ticket
    Rails.cache.write(TASK_KEY, 'ep-live', expires_in: 60)
    ForemanTasks::Task.stubs(:find_by).with(id: 'ep-live').returns(stub(state: 'running'))

    assert cr.iso_delete('host.example.com.iso', UUID)

    assert fog.calls.none? { |c| c.first == :remove_files }, 'the live task sweeps after its own attach'
  end
end
