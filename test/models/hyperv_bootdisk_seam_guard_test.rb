# frozen_string_literal: true

require 'test_helper'
require 'active_support/test_case'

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

# bootdisk PR-5: the Host::Managed-side SEAM the opt-in opens. Two pieces.
#
# (1) Decision 1's payload-staleness guard, on in-memory state, refusing
#     exactly the case where a step will write an address the ALREADY-GENERATED
#     ISO cannot carry — and nothing else. Core fills blank addresses in TWO
#     places (before_validation :set_ip_address at managed.rb:338, and
#     setComputeIPAM inside queue_compute_create); the before_validation fill
#     runs BEFORE the bootdisk ISO generates (generate is priority 5), so
#     dhcp/db/random_db/external_ipam addresses are already home at
#     generation time. What remains blank at validation is EUI-64 — its fill
#     waits for a MAC that only exists after create — so exactly a CREATE with
#     a blank behind a mac-based IPAM is refused. The plan wrote the gate as
#     provision_method 'full_host'; the INSTALLED 24.1.0 registers exactly ONE
#     provision method, 'bootdisk' (engine.rb:49), and its own full-host queue
#     gate is `provision_method == 'bootdisk' && ((old.nil? || !old.build?) &&
#     build?)` (orchestration/compute.rb:29) — the guard mirrors the queue's
#     own gate or it is dead code. Per Decision 6 a blank MAC itself NEVER
#     refuses: Hyper-V always answers compute_provides?(:mac) true.
#
# (2) The iso_upload_storage key: the bootdisk gem ships NO widget for it
#     (grepped 24.1.0 views/lib/helpers: zero writers), so it is set via
#     API/hammer and rides host.compute_attributes. Core stores that hash in
#     NO hosts column (probe: assigning the key marks no dirty column, and
#     columns_hash['compute_attributes'] is nil), so its only home is the
#     CURRENT request's accessor — a submission that omits the key leaves the
#     request without a destination on BOTH entrypoints, and no seam can
#     invent one. What the plugin guarantees is pass-through: a submission
#     that names the key keeps it through #update untouched. Where the loss
#     of an omitted key surfaces is pinned at the tail.
class HypervBootdiskSeamGuardTest < ActiveSupport::TestCase
  alias assert_not refute

  IPAM_NONE = IPAM::MODES[:none].freeze
  EXISTING_UUID = 'bd5-existing-uuid'

  # A nic wearing the real contract the guard reads (the iso suite's
  # MachineStub convention): managed/primary are columns, and
  # mac_based_ipam? takes the REQUIRED field argument (nic/base.rb:252) —
  # answered per field from the mac_based map. primary?/managed? aliases
  # exist because core's flag lookup (get_interface_by_flag) may call either
  # shape, and the F2 case drives that real delegate.
  class NicStub
    attr_reader :managed, :primary, :subnet, :subnet6, :ip, :ip6

    def initialize(managed: true, primary: false, subnet: nil, subnet6: nil,
                   ip: nil, ip6: nil, mac_based: {})
      @managed = managed
      @primary = primary
      @subnet = subnet
      @subnet6 = subnet6
      @ip = ip
      @ip6 = ip6
      @mac_based = mac_based
    end

    alias managed? managed
    alias primary? primary

    def mac_based_ipam?(field)
      @mac_based.fetch(field, false)
    end
  end

  # A booted-Foreman Host::Managed with its answers stubbed (the built-seam
  # suite's convention): the guard reads ONLY in-memory state, so every read
  # it makes is answered here and anything else it touches fails loudly.
  def guard_host(provision_method: 'bootdisk', build: true, old: nil, uuid: nil,
                 mac_based_subnet: false, mac_based_subnet6: false, nics: :eui64_blank)
    host = Host::Managed.new(name: 'bd5.example.com', provision_method: provision_method)
    host.build = build
    # The seam rides EVERY provider (it is included onto Host::Managed); these
    # cases are the Hyper-V context its contract answers for — the non-Hyper-V
    # tests override this stub on purpose.
    host.stubs(:provider).returns('Hyper-V')
    if uuid
      # A uuid means the machine was created: the instance reads persisted.
      # (A Host::Managed.new is a new record whatever the uuid column says.)
      host.uuid = uuid
      host.stubs(:new_record?).returns(false)
    end
    host.stubs(:old).returns(old)
    # Hyper-V always answers true for :mac (Decision 6 item 6: the guard must
    # not turn that ever-true fact into an over-refusal).
    host.stubs(:compute_provides?).with(:mac).returns(true)
    # Answered at BOTH levels on purpose: the host-level call answers the
    # core delegate (managed.rb:306 forwards to primary_interface), and the
    # primary nic answers it directly — the guard's own path. Keeping the
    # pair means the harness passes on the delegate shape AND on the
    # primary-detected shape, so it cannot mask a silent move between them.
    host.stubs(:mac_based_ipam?).with(:subnet).returns(mac_based_subnet)
    host.stubs(:mac_based_ipam?).with(:subnet6).returns(mac_based_subnet6)
    host.stubs(:interfaces).returns(
      case nics
      when :eui64_blank
        [primary_nic(mac_based_subnet, mac_based_subnet6, subnet6: stub(ipam: 'eui-64'))]
      when :eui64_filled
        [primary_nic(mac_based_subnet, mac_based_subnet6, subnet6: stub(ipam: 'eui-64'), ip6: 'fe80::1')]
      when :none_blank
        [primary_nic(mac_based_subnet, mac_based_subnet6, subnet: stub(ipam: IPAM_NONE))]
      when :dhcp_filled
        [primary_nic(mac_based_subnet, mac_based_subnet6, subnet: stub(ipam: 'dhcp'), ip: '192.0.2.7')]
      when :unmanaged_blank
        [primary_nic(mac_based_subnet, mac_based_subnet6, managed: false, subnet6: stub(ipam: 'eui-64'))]
      else
        nics
      end
    )
    host
  end

  def rebuild_old
    old = Host::Managed.new(name: 'bd5.example.com', provision_method: 'bootdisk')
    old.stubs(:build?).returns(false) # the built transition; rebuild flips build back on
    old
  end

  # Every single-nic scenario wears the primary flag: the guard's gate rides
  # the PRIMARY nic (core's setComputeIPAM gate is primary-only,
  # orchestration/compute.rb:80-83), so a flagless nic would short-circuit
  # it for reasons unrelated to the case under test.
  def primary_nic(mac_based_subnet, mac_based_subnet6, **attrs)
    NicStub.new(primary: true,
                mac_based: { subnet: mac_based_subnet, subnet6: mac_based_subnet6 },
                **attrs)
  end

  # ---- Decision 1: the guard refuses the stale-payload create, and nothing else ----

  test 'a create whose ip6 is blank behind a mac-based (EUI-64) subnet6 is refused' do
    host = guard_host(mac_based_subnet6: true)

    assert host.bootdisk_payload_would_go_stale?,
           'the EUI-64 fill waits for a MAC that only exists after create — the ISO generated now ' \
           'would carry no address for the interface it configures'
  end

  test 'a rebuild is NOT refused: queue_compute_update has no IPAM step to diverge' do
    host = guard_host(old: rebuild_old, uuid: EXISTING_UUID, mac_based_subnet6: true)

    assert_not host.bootdisk_payload_would_go_stale?
  end

  test 'a blank address behind a None-IPAM subnet is NOT refused: nothing is ever filled, so nothing goes stale' do
    host = guard_host(mac_based_subnet: false, mac_based_subnet6: false, nics: :none_blank)

    assert_not host.bootdisk_payload_would_go_stale?
  end

  test 'a NON-mac-based IPAM create is NOT refused with blanks: before_validation owns those' do
    # The plan's list item 3, expressed honestly: dhcp/db/random_db/
    # external_ipam fill in before_validation (before generation), so core's
    # own IP-presence validation owns any blank there — the guard's mac-based
    # condition is what keeps this refused-case set empty.
    host = guard_host(mac_based_subnet: false, mac_based_subnet6: false, nics: :dhcp_filled)

    assert_not host.bootdisk_payload_would_go_stale?
  end

  test 'a blank ip6 behind EUI-64 whose address is already filled is NOT refused: the guard acts on blanks only' do
    host = guard_host(mac_based_subnet6: true, nics: :eui64_filled)

    assert_not host.bootdisk_payload_would_go_stale?
  end

  test 'an UNMANAGED blank behind EUI-64 is NOT refused: the guard walks managed nics only' do
    host = guard_host(mac_based_subnet6: true, nics: :unmanaged_blank)

    assert_not host.bootdisk_payload_would_go_stale?
  end

  test 'a plain build host and a bootdisk config-disk host (build false) never reach the guard' do
    assert_not guard_host(provision_method: 'build', mac_based_subnet6: true).bootdisk_payload_would_go_stale?
    assert_not guard_host(build: false, mac_based_subnet6: true).bootdisk_payload_would_go_stale?
  end

  test 'the refusal lands as an errors.add on base naming the fix, not as an exception' do
    host = guard_host(mac_based_subnet6: true)

    host.validate_bootdisk_payload_would_go_stale

    message = host.errors[:base].join(' ')
    assert_includes message, 'boot disk'
    assert_includes message, 'EUI-64'
  end

  test 'the same EUI-64 blanks on ANOTHER provider pass untouched: the contract is Hyper-V alone' do
    host = guard_host(mac_based_subnet6: true)
    host.stubs(:provider).returns('Libvirt')

    assert_not host.bootdisk_payload_would_go_stale?

    host.validate_bootdisk_payload_would_go_stale
    assert_empty host.errors[:base],
                 'a VMware/Libvirt/oVirt/Proxmox create must not be refused with a Hyper-V MAC story'
  end

  test 'the guard is REGISTERED on Host::Managed: prepend left it unregistered (probe)' do
    # The first implementation PREPENDED this ActiveSupport::Concern beside
    # HostManagedExtensions. The module then sat in the ancestor chain, the
    # predicate worked when called, and the validate callback was NOT
    # registered — a guard that only runs when someone remembers to call it
    # (probed against the booted app: SEAM_ANCESTOR=true,
    # SEAM_REGISTERED=false). Registration is a separate fact from the
    # method existing, so it is asserted as its own fact.
    assert_includes Host::Managed._validate_callbacks.map(&:filter), :validate_bootdisk_payload_would_go_stale
  end

  test 'a host whose nics carry no primary flag answers NOT stale: no raise from the allow_nil-less delegate' do
    # Core delegates mac_based_ipam? to primary_interface WITHOUT allow_nil
    # (managed.rb:306) and primary_interface is a flag lookup
    # (host/base.rb:268-270) — nil on a host whose interfaces lack the flag.
    # Core only ever calls the delegate from after_validation/orchestration;
    # this guard runs INSIDE the validation cycle, where a NoMethodError
    # would 500 the save instead of letting check_interfaces (managed.rb:691)
    # report the missing primary (review, F2). The predicate is UNSTUBBED
    # here on purpose: the real delegate must be the thing that used to blow.
    host = Host::Managed.new(name: 'bd5.example.com', provision_method: 'bootdisk')
    host.build = true
    host.stubs(:old).returns(nil)
    # Hyper-V context: without it the provider guard answers before the real
    # delegate below is ever reached, and the test would pass proving nothing.
    host.stubs(:provider).returns('Hyper-V')
    host.stubs(:compute_provides?).with(:mac).returns(true)
    host.stubs(:interfaces).returns(
      [NicStub.new(primary: false, subnet6: stub(ipam: 'eui-64'), ip6: nil,
                   mac_based: { subnet6: true })]
    )

    assert_not host.bootdisk_payload_would_go_stale?
  end

  test 'a SECONDARY blank behind EUI-64 with a non-mac-based primary is NOT refused: gate primary, fill all' do
    # Documented scope (review, F7): core's setComputeIPAM GATE is
    # primary-only (orchestration/compute.rb:80-83 — mac_based_ipam? reads
    # the primary's subnet), while the FILL walks every managed nic
    # (managed.rb:600-606). So with a DHCP primary, core never queues the
    # EUI-64 fill for the secondary either — nothing fills, nothing goes
    # stale, no refusal. A test with two nics is the only place this split
    # is expressible at all.
    nics = [
      NicStub.new(primary: true, subnet: stub(ipam: 'dhcp'), ip: '192.0.2.7'),
      NicStub.new(subnet6: stub(ipam: 'eui-64'), ip6: nil)
    ]
    host = guard_host(nics: nics)

    assert_not host.bootdisk_payload_would_go_stale?
  end

  # ---- the iso_upload_storage pass-through ---------------------------------------

  def carrying_host(stored)
    host = Host::Managed.new(name: 'bd5.example.com')
    host.stubs(:compute_attributes).returns(stored)
    host
  end

  test 'a submission that names iso_upload_storage rides #update untouched' do
    host = carrying_host({})
    host.stubs(:provider).returns('Hyper-V')
    host.stubs(:save).returns(false)
    submitted = { 'compute_attributes' => { 'memory_startup' => '1024',
                                            'iso_upload_storage' => 'C:\\ClusterStorage\\Volume1' },
                  'interfaces_attributes' => { '0' => { 'ip' => '192.0.2.10' } } }

    host.update(submitted)

    # The injection DID run (the rows landed nested where fog reads them),
    # and the key the plugin does not own came through byte-identical.
    assert_equal({ '0' => { 'ip' => '192.0.2.10' } },
                 submitted['compute_attributes']['interfaces_attributes'])
    assert_equal 'C:\\ClusterStorage\\Volume1',
                 submitted['compute_attributes']['iso_upload_storage'],
                 'the interface injection must not touch keys it does not own'
  end

  # ---- the omitted key on both entrypoints (installed-core read) --------------------
  #
  # Api::V2::HostsController#update (installed core, hosts_controller.rb:
  # 158-164 — def at 158, attributes= at 162, save at 164, read line-wise in
  # the installed gem) does @host.attributes = host_attributes(...) + @host.save —
  # #update is NEVER called; the UI controller DOES call it
  # (hosts_controller.rb:120 @host.update(attributes), read the same way).
  # compute_attributes is the plain attr_accessor Orchestration::Compute
  # declares (installed orchestration/compute.rb:9, inside included do — the
  # raw accessor is owned by Host::Managed itself), and
  # this install stores it in NO hosts column (the same read: assigning the key
  # marks no dirty column — changes stayed name/type — and
  # columns_hash['compute_attributes'] is nil), so attributes= writes the
  # hash WHOLE and the save's own orchestration reads whatever THIS request
  # put on the accessor. An update that omits iso_upload_storage therefore
  # proceeds without a destination on BOTH entrypoints — symmetric, and a
  # caller that wants the ISO somewhere must name the key. The third test
  # pins WHERE the loss surfaces: installed bootdisk 24.1.0 reads
  # compute_attributes&.with_indifferent_access&.dig(:iso_upload_storage) at
  # orchestration time (its orchestration/compute.rb:76-77) and hands it to
  # iso_upload as storage_id (:61), whose blank-id refusal names the failure
  # at the queued build instead of writing an ISO toward an undefined
  # destination.

  test 'the API controller shape (attributes= then save) REPLACES compute_attributes ' \
       'whole: the omitted iso_upload_storage is gone' do
    host = Host::Managed.new(name: 'bd5.example.com')
    host.compute_attributes = { 'memory_startup' => '1024', 'iso_upload_storage' => 'C:\\ClusterStorage\\Volume1' }

    # Exactly the controller line — plain accessor write, no carry seam:
    # hosts_controller.rb:162 @host.attributes = host_attributes(...).
    host.attributes = { 'compute_attributes' => { 'memory_startup' => '2048' } }

    assert_equal({ 'memory_startup' => '2048' }, host.compute_attributes)
  end

  test 'the SAME submission through #update loses it too: with the carry gone both entrypoints are symmetric' do
    host = Host::Managed.new(name: 'bd5.example.com')
    host.stubs(:provider).returns('Hyper-V')
    host.stubs(:save).returns(false)
    host.compute_attributes = { 'memory_startup' => '1024', 'iso_upload_storage' => 'C:\\ClusterStorage\\Volume1' }

    host.update('compute_attributes' => { 'memory_startup' => '2048' })

    # #update injects the interface rows and saves through the SAME whole-hash
    # accessor write the API path uses; with no key in the submission there is
    # no destination to carry, and the accessor ends exactly as bare core
    # would leave it — the entrypoints no longer differ on this key.
    assert_equal({ 'memory_startup' => '2048' }, host.compute_attributes)
  end

  test 'the loss surfaces at the queued build as a nil storage id — and a nil now rides the placement default' do
    host = Host::Managed.new(name: 'bd5.example.com')
    host.compute_attributes = { 'memory_startup' => '1024', 'iso_upload_storage' => 'C:\\ClusterStorage\\Volume1' }
    host.attributes = { 'compute_attributes' => { 'memory_startup' => '2048' } }

    # bootdisks EXACT orchestration-time read (24.1.0
    # orchestration/compute.rb:76-77), then the same hand-off :61 makes.
    storage_id = host.compute_attributes&.with_indifferent_access&.dig(:iso_upload_storage)
    assert_nil storage_id

    cr = ForemanHyperv::Hyperv.new(name: 'test-cr', url: 'https://host.example:5985', user: 'u', password: 'p')
    # PR 4 replaced the named blank-storage refusal with the placement
    # default, so the nil proceeds PAST every input gate and dies at the
    # ride read. Dying there rather than on a storage-id message is the
    # proof the input gate let it through; the build derives the machines
    # own root instead of failing the host.
    cr.stubs(:find_real_vm_by_uuid).raises(Fog::Hyperv::Errors::ServiceError.new('the endpoint is unreachable'))

    error = assert_raises(Fog::Hyperv::Errors::ServiceError) { cr.iso_upload(__FILE__, EXISTING_UUID, storage_id: storage_id) }

    assert_equal 'the endpoint is unreachable', error.message, 'a blank storage id is no longer an input error'
  end
end
