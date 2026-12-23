# frozen_string_literal: true

require 'test_helper'
require 'active_support/test_case'
require 'digest'
require 'tmpdir'
require 'fileutils'
require 'socket'
require 'timeout'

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

# The transfer shelf's door moved from an Apache Alias onto the plugin's own
# controller. This file owns the STORE side
# of that move — the served route answering it is a sibling integration file
# (test/controllers/bootdisk_pull_endpoint_test.rb):
#
#   * the roots and the pull base URL are registered settings (BLANK defaults
#     keep the dormant state the default); the store resolves them per
#     operation — override accessor first (tests), else the setting — and
#     NOTHING reads a Setting at boot: a fresh install boots and migrates
#     before plugin settings exist.
#   * iso_upload ensures the shelf exists (served 0711, staging 0700 — the
#     modes that serve while hiding the listing) before staging into it; an existing
#     root keeps whatever mode the operator set.
#   * the pull URL derives from the pull base URL setting first and the
#     unattended URL second (hosts may reach Foreman on a different authority
#     than provisioning uses — split containers, NAT, a site front end); a
#     blank pair refuses before a byte is written, so no orphan can sit in the
#     served root behind a URL nobody gave the host.
#   * stage() then PROBES the composed URL (the pre-stage check): the
#     misconfiguration class — typo'd host, dead port — answers in five
#     seconds instead of after a 245 MB hash pass and a hung ride. The probe
#     seam is pull_url_reachable?, and its honest scope is Foreman's own
#     network view: the node-side truth is the pull itself, which fog verifies
#     status, size and sha256 end to end. The Apache-era drop-in check this
#     probe replaced is gone with the Alias (review P1.6) — the installer
#     purge that made it load-bearing cannot purge a Rails route.
#   * staged_file is the controller's ONE read: the store's own name contract
#     gates the path before the roots resolve, so a URL can never name a file
#     stage() would not have written.
class HypervBootdiskEndpointTest < ActiveSupport::TestCase
  UUID = '1c51c4ee-df90-4cee-a9f7-218888711248'
  CR_URL = 'https://hyperv.example.com:5985'

  # Answers what Fog::Hyperv::Compute::Server really exposes (see the PR-2
  # suite for why each field looks like this); iso_upload reads only the
  # machine stub through the CR, never a drive.
  class MachineStub
    attr_reader :id, :state, :generation, :computer_name

    def initialize(id = HypervBootdiskEndpointTest::UUID, state: :Off, generation: :UEFI,
                   computer_name: 'NODE1', secure_boot: false)
      @id = id
      @state = state
      @generation = generation
      @computer_name = computer_name
      @secure_boot = secure_boot
    end

    # The ride check refuses Secure Boot off the LIVE model
    # (FogExtensions::Hyperv::Server#foreman_firmware_type). This suite tests
    # the endpoint wiring, so the stub answers the real shape with Secure
    # Boot off; the refusal itself is pinned in hyperv_bootdisk_iso_test.rb.
    def foreman_firmware_type
      return 'bios' if generation == :BIOS

      @secure_boot ? 'uefi_secure_boot' : 'uefi'
    end
  end

  # A fog partner with everything iso_upload's own path calls, the pull
  # included. The store and the ride checks are the subject here; the fog
  # surface is the partner.
  class FogBootdisk
    attr_reader :calls

    def initialize
      @calls = []
    end

    def supports_clusters? = true

    def fetch_url_to_path(url:, path:, sha256:, size:, **options)
      @calls << [:fetch_url_to_path, url, path, sha256, size, options]
      size
    end
  end

  setup do
    @root = Dir.mktmpdir('bd4')
    @served = File.join(@root, 'served')
    @staging = File.join(@root, 'staging')
    ForemanHyperv::BootdiskTransfer.served_root = @served
    ForemanHyperv::BootdiskTransfer.staging_root = @staging
    # The probe reaches the network (a five-second TCP connect); the store
    # and the URL rules are the subject here, so answer it reachable and let
    # the probe battery below (and the refusal it drives) own the detail.
    ForemanHyperv::BootdiskTransfer.stubs(:pull_url_reachable?).returns(true)
  end

  teardown do
    ForemanHyperv::BootdiskTransfer.served_root = nil
    ForemanHyperv::BootdiskTransfer.staging_root = nil
    FileUtils.remove_entry(@root) if @root && File.directory?(@root)
  end

  def build_cr(fog = FogBootdisk.new)
    cr = ForemanHyperv::Hyperv.new(name: 'test-cr', url: CR_URL, user: 'u', password: 'p')
    cr.stubs(:client).returns(fog)
    cr.stubs(:storage_roots).returns(['C:\VMs'])
    machine = MachineStub.new
    # The writers and the ride's own steps read the machine through the
    # real-read seam and the writers' finder; the claim-backed stand-in and
    # the lazy route live on find_vm_by_uuid only, and this suite drives
    # neither.
    cr.stubs(:find_real_vm_by_uuid).returns(machine)
    cr.stubs(:find_vm_for_change).returns(machine)
    cr.stubs(:endpoint_cluster).returns(nil)
    cr.stubs(:endpoint_serves_node?).returns(true)
    [cr, fog]
  end

  def make_iso(dir, name = 'host.example.com.iso', bytes: 'ISO-PAYLOAD')
    path = File.join(dir, name)
    File.binwrite(path, bytes)
    path
  end

  # The catch-all answers EVERY other Setting read with '' — in the booted
  # suite the Setting store is real, and a stray read returning a production
  # default would hide which of these three settings actually drives the URL.
  def stub_urls(unattended: 'http://foreman.test', base: '')
    Setting.stubs(:[]).returns('')
    Setting.stubs(:[]).with(:unattended_url).returns(unattended)
    Setting.stubs(:[]).with(:hyperv_bootdisk_pull_base_url).returns(base)
    # The allow-HTTP key answers true (the shipped default): the catch-all
    # would hand the fail-closed boolean gate '', and every http pull would
    # refuse before the behavior under test is reached.
    Setting.stubs(:[]).with(:hyperv_bootdisk_allow_http_pull).returns(true)
  end

  # ---- the settings -------------------------------------------------------------

  test 'the roots and the pull base URL are registered settings and ship BLANK — the dormant state is the default' do
    assert_equal '', Foreman.settings[:hyperv_bootdisk_pull_root]
    assert_equal '', Foreman.settings[:hyperv_bootdisk_staging_root]
    assert_equal '', Foreman.settings[:hyperv_bootdisk_pull_base_url]
  end

  test 'the store reads the settings when nothing overrides them — no initializer, no boot-time Setting read' do
    FileUtils.mkdir_p([@served, @staging])
    ForemanHyperv::BootdiskTransfer.served_root = nil
    ForemanHyperv::BootdiskTransfer.staging_root = nil
    stub_urls
    Setting.stubs(:[]).with(:hyperv_bootdisk_pull_root).returns(@served)
    Setting.stubs(:[]).with(:hyperv_bootdisk_staging_root).returns(@staging)
    src = make_iso(@root)

    staged = ForemanHyperv::BootdiskTransfer.stage(src, machine: UUID)

    assert File.file?(File.join(@served, "#{staged.nonce}.iso")), 'the setting-configured shelf is the shelf'
    assert_match %r{\Ahttp://foreman\.test/bootdisk-pull/[0-9a-f]{32}\.iso\z}, staged.url,
                 'a blank base URL derives from the unattended URL, exactly as the Apache-era URL did'
  end

  test 'override unset AND setting blank still refuses before writing — the shelf stays shut until configured' do
    ForemanHyperv::BootdiskTransfer.served_root = nil
    ForemanHyperv::BootdiskTransfer.staging_root = nil
    Setting.stubs(:[]).returns('')
    src = make_iso(@root)

    assert_raises(ForemanHyperv::BootdiskTransfer::ConfiguredRootError) do
      ForemanHyperv::BootdiskTransfer.stage(src, machine: UUID)
    end
    assert_equal ['host.example.com.iso'], Dir.children(@root),
                 'the dormant refusal wrote nothing anywhere — the shelf is not even created'
  end

  # ---- the pull URL: derivation, precedence, refusal ------------------------------

  test 'the base URL override wins over the unattended URL, and the probe is asked about the OVERRIDE' do
    FileUtils.mkdir_p([@served, @staging])
    stub_urls(unattended: 'http://prov.example.com', base: 'https://pull.example.com:8443')
    ForemanHyperv::BootdiskTransfer.unstub(:pull_url_reachable?)
    # The probe must see the URL the HOST will pull from, not the
    # provisioning URL the override exists to replace.
    ForemanHyperv::BootdiskTransfer.expects(:pull_url_reachable?)
                                   .with('https://pull.example.com:8443/bootdisk-pull')
                                   .returns(true)
    src = make_iso(@root)

    staged = ForemanHyperv::BootdiskTransfer.stage(src, machine: UUID)

    assert_match %r{\Ahttps://pull\.example\.com:8443/bootdisk-pull/[0-9a-f]{32}\.iso\z}, staged.url
  end

  test 'a blank base URL with a set unattended URL derives — and one trailing slash is chomped' do
    FileUtils.mkdir_p([@served, @staging])
    stub_urls(unattended: 'https://foreman.test/')
    src = make_iso(@root)

    staged = ForemanHyperv::BootdiskTransfer.stage(src, machine: UUID)

    assert_match %r{\Ahttps://foreman\.test/bootdisk-pull/[0-9a-f]{32}\.iso\z}, staged.url,
                 'one pasted trailing slash is the common misconfiguration; joining it blind gives //'
  end

  test 'a blank PAIR refuses before a byte is written, naming both settings' do
    FileUtils.mkdir_p([@served, @staging])
    stub_urls(unattended: '', base: '')
    src = make_iso(@root)

    error = assert_raises(ForemanHyperv::OperationRefused) do
      ForemanHyperv::BootdiskTransfer.stage(src, machine: UUID)
    end

    assert_includes error.message, 'boot disk pull base URL'
    assert_includes error.message, 'unattended URL'
    assert_empty Dir.children(@served)
    assert_empty Dir.children(@staging)
  end

  # ---- the pre-stage probe ------------------------------------------------------

  test 'an unreachable pull URL refuses BEFORE staging, naming the URL and the setting' do
    FileUtils.mkdir_p([@served, @staging])
    stub_urls
    ForemanHyperv::BootdiskTransfer.stubs(:pull_url_reachable?).returns(false)
    src = make_iso(@root)

    error = assert_raises(ForemanHyperv::OperationRefused) do
      ForemanHyperv::BootdiskTransfer.stage(src, machine: UUID)
    end

    assert_includes error.message, 'http://foreman.test/bootdisk-pull',
                    'the refusal names the exact URL the probe could not open'
    assert_includes error.message, 'pull base URL',
                    'and the setting that overrides the derivation — the typo lives in one of them'
    assert_includes error.message, 'Nothing was staged.'
    assert_empty Dir.children(@served)
    assert_empty Dir.children(@staging),
                 'the probe rides the URL-first line, before the hash pass over a 245 MB file'
  end

  # The seam itself, without a network: TCP-only on purpose — a TLS
  # handshake check would refuse a legitimate base URL whose certificate the
  # system store does not carry, while every real puller negotiates it fine.
  # Deliberately UNSTUBS the setup predicate and answers the socket layer,
  # because the whole claim under test is what the predicate asks the socket.

  test 'the probe opens exactly the URL authority — host and scheme-correct port' do
    ForemanHyperv::BootdiskTransfer.unstub(:pull_url_reachable?)
    Socket.expects(:tcp).with do |host, port, opts|
      host == 'pull.example.com' && port == 8443 && opts[:connect_timeout] == 5
    end

    assert ForemanHyperv::BootdiskTransfer.pull_url_reachable?('https://pull.example.com:8443/bootdisk-pull')
  end

  test 'the probe defaults the port from the scheme' do
    ForemanHyperv::BootdiskTransfer.unstub(:pull_url_reachable?)
    Socket.expects(:tcp).with do |host, port, opts|
      host == 'foreman.test' && port == 80 && opts[:connect_timeout] == 5
    end

    assert ForemanHyperv::BootdiskTransfer.pull_url_reachable?('http://foreman.test/bootdisk-pull')
  end

  test 'an IPv6 literal reaches the socket layer without brackets' do
    ForemanHyperv::BootdiskTransfer.unstub(:pull_url_reachable?)
    # uri.host keeps the brackets the socket layer refuses; uri.hostname
    # strips them — the literal must arrive bracketless.
    Socket.expects(:tcp).with do |host, port, opts|
      host == '2001:db8::1' && port == 8000 && opts[:connect_timeout] == 5
    end

    assert ForemanHyperv::BootdiskTransfer.pull_url_reachable?('http://[2001:db8::1]:8000/bootdisk-pull')
  end

  test 'a refused connection answers unreachable' do
    ForemanHyperv::BootdiskTransfer.unstub(:pull_url_reachable?)
    Socket.expects(:tcp).raises(Errno::ECONNREFUSED)

    assert_not ForemanHyperv::BootdiskTransfer.pull_url_reachable?('http://foreman.test/bootdisk-pull')
  end

  test 'a silent endpoint answers unreachable — the connect timeout is a refusal, not a hang' do
    ForemanHyperv::BootdiskTransfer.unstub(:pull_url_reachable?)
    Socket.expects(:tcp).raises(Errno::ETIMEDOUT)

    assert_not ForemanHyperv::BootdiskTransfer.pull_url_reachable?('http://foreman.test/bootdisk-pull')
  end

  test 'a name that never resolves answers unreachable' do
    ForemanHyperv::BootdiskTransfer.unstub(:pull_url_reachable?)
    Socket.expects(:tcp).raises(SocketError)

    assert_not ForemanHyperv::BootdiskTransfer.pull_url_reachable?('http://nowhere.example/bootdisk-pull')
  end

  test 'shapes the probe cannot open never touch the network' do
    ForemanHyperv::BootdiskTransfer.unstub(:pull_url_reachable?)
    Socket.expects(:tcp).never

    ['', 'not a url', 'ftp://foreman.test/bootdisk-pull', 'http://', 'http:///no-host'].each do |candidate|
      assert_not ForemanHyperv::BootdiskTransfer.pull_url_reachable?(candidate), "#{candidate} must answer false"
    end
  end

  # ---- the stage walk's failure legs: a refusal leaves nothing behind ---------------
  # stage() copies under a one-shot nonce, fsyncs, writes the sidecar, then
  # renames into the served shelf — and ANY failure on the way removes the
  # temp, the sidecar and any partial final file before re-raising. rm_f
  # swallows ENOENT, so the sweep runs whether or not each piece was written.

  test 'a copy failure leaves neither temp, sidecar nor final behind' do
    FileUtils.mkdir_p([@served, @staging])
    stub_urls
    src = make_iso(@root)
    FileUtils.stubs(:cp).raises(Errno::ENOENT)

    assert_raises(Errno::ENOENT) { ForemanHyperv::BootdiskTransfer.stage(src, machine: UUID) }

    assert_empty Dir.children(@served)
    assert_empty Dir.children(@staging)
  end

  test 'a chmod failure leaves neither temp, sidecar nor final behind' do
    FileUtils.mkdir_p([@served, @staging])
    stub_urls
    src = make_iso(@root)
    File.stubs(:chmod).raises(Errno::EPERM)

    assert_raises(Errno::EPERM) { ForemanHyperv::BootdiskTransfer.stage(src, machine: UUID) }

    assert_empty Dir.children(@served)
    assert_empty Dir.children(@staging)
  end

  test 'an fsync failure leaves neither temp, sidecar nor final behind' do
    FileUtils.mkdir_p([@served, @staging])
    stub_urls
    src = make_iso(@root)
    # Only the temp's durability open — the .iso.part 'rb' open that carries
    # a block — is made to fail; every other open rides the real filesystem,
    # the source file's own reads included (a mocha parameter-restricted stub
    # would refuse those instead of passing them through).
    real_open = File.method(:open)
    File.define_singleton_method(:open) do |*args, &blk|
      path, mode = args
      raise IOError, 'the durability open failed' if path.to_s.end_with?('.iso.part') && mode == 'rb' && blk

      real_open.call(*args, &blk)
    end

    begin
      assert_raises(IOError) { ForemanHyperv::BootdiskTransfer.stage(src, machine: UUID) }

      assert_empty Dir.children(@served)
      assert_empty Dir.children(@staging)
    ensure
      File.define_singleton_method(:open, real_open)
    end
  end

  test 'a sidecar failure leaves neither temp, sidecar nor final behind' do
    FileUtils.mkdir_p([@served, @staging])
    stub_urls
    src = make_iso(@root)
    File.stubs(:write).raises(Errno::ENOSPC)

    assert_raises(Errno::ENOSPC) { ForemanHyperv::BootdiskTransfer.stage(src, machine: UUID) }

    assert_empty Dir.children(@served)
    assert_empty Dir.children(@staging)
  end

  test 'a rename failure leaves neither temp, sidecar nor final behind' do
    FileUtils.mkdir_p([@served, @staging])
    stub_urls
    src = make_iso(@root)
    FileUtils.stubs(:mv).raises(Errno::EXDEV)

    assert_raises(Errno::EXDEV) { ForemanHyperv::BootdiskTransfer.stage(src, machine: UUID) }

    assert_empty Dir.children(@served)
    assert_empty Dir.children(@staging)
  end

  # ---- the controller's one read -----------------------------------------------------

  test 'staged_file returns exactly the final staged file for its served-root name' do
    FileUtils.mkdir_p([@served, @staging])
    stub_urls
    src = make_iso(@root)
    staged = ForemanHyperv::BootdiskTransfer.stage(src, machine: UUID)

    found = ForemanHyperv::BootdiskTransfer.staged_file("#{staged.nonce}.iso")

    assert_equal File.join(@served, "#{staged.nonce}.iso"), found
  end

  test 'staged_file answers nil for a well-shaped name with no file behind it' do
    FileUtils.mkdir_p([@served, @staging])

    assert_nil ForemanHyperv::BootdiskTransfer.staged_file('0123456789abcdef0123456789abcdef.iso')
  end

  test 'staged_file gates on the NAME before the roots — junk cannot even resolve a path' do
    # Dormant store: a good name raises (the shelf is not configured), a bad
    # name answers nil WITHOUT reaching that question — the controller's
    # name contract runs before any filesystem thought.
    ForemanHyperv::BootdiskTransfer.served_root = nil
    Setting.stubs(:[]).returns('')

    ['bootdisk.iso', 'nope.txt', '0123456789ABCDEF0123456789ABCDEF.iso',
     '../../etc/passwd', 'x' * 40].each do |junk|
      assert_nil ForemanHyperv::BootdiskTransfer.staged_file(junk), "#{junk} is not a served-root name"
    end
    assert_raises(ForemanHyperv::BootdiskTransfer::ConfiguredRootError) do
      ForemanHyperv::BootdiskTransfer.staged_file('0123456789abcdef0123456789abcdef.iso')
    end
  end

  # ---- ensuring the shelf ---------------------------------------------------------

  test 'ensure_roots! creates what is missing at the documented modes and never re-modes what it did not create' do
    FileUtils.mkdir_p(@served)
    File.chmod(0o750, @served)

    ForemanHyperv::BootdiskTransfer.ensure_roots!

    assert_equal 0o750, File.stat(@served).mode & 0o777,
                 'an operator-mode root stays operator-mode: the ensure creates, it does not police'
    assert File.directory?(@staging)
    assert_equal 0o700, File.stat(@staging).mode & 0o777,
                 'the staging root lands 0700 — unserved and unlistable, whatever the worker umask was'
  end

  test 'ensure_roots! creates the SERVED root at 0711 — the mode that serves while hiding the listing' do
    ForemanHyperv::BootdiskTransfer.ensure_roots!

    assert_equal 0o711, File.stat(@served).mode & 0o777
  end

  test 'ensure_roots! lets a real filesystem failure travel — a shelf that cannot exist is broken, not dormant' do
    # Under root the permission bits are a lie, so the un-creatable root is a
    # path THROUGH a regular file: ENOTDIR answers root and mortal alike.
    blocker = File.join(@root, 'blocker')
    File.write(blocker, 'not a directory')
    ForemanHyperv::BootdiskTransfer.served_root = File.join(blocker, 'served')

    assert_raises(SystemCallError) { ForemanHyperv::BootdiskTransfer.ensure_roots! }
  end

  test 'iso_upload creates the shelf it stages onto — a configured-but-fresh install TRANSFERS' do
    cr, fog = build_cr
    stub_urls
    src = make_iso(@root)

    answer = cr.iso_upload(src, UUID, storage_id: 'C:\VMs')

    assert_equal File.size(src), answer,
                 'pre-PR-3 this raises Errno::ENOENT: stage() copied into a staging root the installer ' \
                 'window never created — the ensure is what a fresh install needs to ride at all'
    assert_equal 0o711, File.stat(@served).mode & 0o777
    assert_equal 0o700, File.stat(@staging).mode & 0o777
    assert_empty Dir.children(@served), 'the ensure creates the shelf; the ensure-deletion still empties it'
    assert_empty Dir.children(@staging)
    fetches = fog.calls.count { |c| c.first == :fetch_url_to_path }
    assert_equal 1, fetches, 'one fetch instruction, exactly — the host-side pull is fog\'s job'
  end

  test 'configured roots are normalized — pasted spaces and trailing slashes cannot create phantom directories' do
    ForemanHyperv::BootdiskTransfer.served_root = " #{@served}/ "
    assert_equal @served, ForemanHyperv::BootdiskTransfer.send(:served_root!),
                 'a pasted " /path " must not stage into a directory whose name starts with a space'
    ForemanHyperv::BootdiskTransfer.served_root = '/'
    assert_equal '/', ForemanHyperv::BootdiskTransfer.send(:served_root!),
                 "chomping a root of '/' down to '' would hand mkdir_p an empty path (ENOENT)"
  end

  test 'ensure_roots! modes every component it CREATES — umask must not hide the served root' do
    deep = File.join(@root, 'srv', 'bootdisk', 'served')
    ForemanHyperv::BootdiskTransfer.served_root = deep
    umask = File.umask(0o077) # the dynflow worker shape: fresh ancestors would land 0700 unchallenged
    begin
      ForemanHyperv::BootdiskTransfer.ensure_roots!
    ensure
      File.umask(umask)
    end

    ancestor = File.join(@root, 'srv')
    assert File.directory?(ancestor)
    assert_equal 0o711, File.stat(ancestor).mode & 0o777,
                 'under a 0077 umask a fresh /…/srv sits at 0700 and no other user can traverse to the ' \
                 'served root — every pull 403s while the settings stay green'
    assert_equal 0o711, File.stat(deep).mode & 0o777
    assert_equal 0o700, File.stat(@staging).mode & 0o777, 'the fresh staging root lands its own 0700'
    assert_equal 0o700, File.stat(@root).mode & 0o777,
                 'the PRE-EXISTING parent (mktmpdir) is not re-moded — the ensure creates, it does not police'
  end
end
