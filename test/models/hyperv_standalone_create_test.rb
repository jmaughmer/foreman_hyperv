# frozen_string_literal: true

require 'test_helper'
require 'active_support/test_case'

# The cluster classification reads that stand under every Hyper-V decision:
# arm (a)'s membership query (1359 and the feature-absent wire code read
# not-clustered, every other answer indeterminate), the dual-marker reads
# (the ClusSvc PARAMS registry key and the cluster database file must both
# answer the not-found exception through a server-side typed try/catch
# token), and the self rung — the machine's computer name must be the name
# the endpoint gives itself. Every unknown — a clustered row, a denied read,
# an unparsable token, an endpoint that cannot name itself — decides nothing
# and refuses, and the rollback on a deterministic create failure detaches
# drives and Remove-VMs, deleting files and folders only where this strand
# provably created them. These need a
# booted Foreman (compute resources are Active Record), so the file looks for
# the app around the plugin — the Foreman tree's rake test:plugins task, or a
# development install — and says so out loud where none exists, rather than
# pretending the tests ran.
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
# fog does not require winrm until a real client connects, and fog's winrm
# utilities are lazy too: the fault classes this suite scripts come from the
# winrm gem itself, so name the dependency the suite actually uses.
require 'winrm' if FOREMAN_BOOT || (defined?(Rails) && Rails.application)

# ActiveSupport::TestCase (not bare Minitest) because these cover model-level
# semantics with Active Record compute resources. The Rails/RefuteMethods
# preference for assert_not_* is honoured the same way the sister suites do
# it: assert_not aliased, assert_not_* from ActiveSupport proper.
class HypervStandaloneCreateTest < ActiveSupport::TestCase
  alias assert_not refute

  VM_NAME = 'create-vm'
  VM_GUID = '94f8b7b0-2a1d-4a1d-9f2e-6c0f1d2e3a4b'
  HOST = 'node1.example.com'

  # What fog's run_cmd hands back (the same three fields fog's own shell
  # return struct carries): the combined pre-flight answers its JSON in stdout.
  ShellOut = Struct.new(:stdout, :stderr, :exitcode)

  # The not-found exception class the absent marker legs carry.
  ITEM_NOT_FOUND = 'System.Management.Automation.ItemNotFoundException'

  # The fog world of this suite: the gate reads (run_wql and the one combined
  # pre-flight) are scripted and recorded, servers.new hands back the VmDouble,
  # and anything else would be a surprise the recorded fog_calls make visible
  # as a failure.
  class GateFog
    attr_accessor :wql_rows, :wql_error, :service_out, :servers_default, :compound_reply
    attr_reader :wql_calls, :cmd_calls, :fog_calls, :compound_calls

    def initialize
      @wql_calls = []
      @cmd_calls = []
      @fog_calls = []
      @compound_calls = []
    end

    def run_wql(query, **kwargs)
      @wql_calls << [query, kwargs.fetch(:_namespace)]
      raise @wql_error if @wql_error

      @wql_rows
    end

    def run_cmd(script, _skip_json: false)
      @cmd_calls << script
      raise @service_out if @service_out.is_a?(Exception)

      @service_out
    end

    # The compound create: one call composes the whole machine. The staged
    # reply is the FOG_ERROR the rollback tests drive; the default answers the
    # success rows.
    def new_vm_compound(**attrs)
      @compound_calls << attrs
      return @compound_reply if @compound_reply

      { vm: { id: VM_GUID, name: VM_NAME, state: 'Off' },
        network_adapters: [], hard_drives: [], role_added: false }
    end

    def servers
      @servers_default
    end

    def method_missing(name, *args)
      @fog_calls << [name, args]
      nil
    end

    def respond_to_missing?(name, include_all = false)
      %i[servers].include?(name) || super
    end

    def fog_calls_named(*names)
      fog_calls.select { |(name, _args)| names.include?(name) }
    end
  end

  # fog's servers collection: the compound's rehydrate turns the answer's
  # rows into the machine model, and the FOG_ERROR rollback builds the
  # partial machine back from the answer's own id.
  class ServersDouble
    attr_reader :load_calls

    def initialize(vm)
      @vm = vm
      @load_calls = []
    end

    def new(_attributes = nil)
      @vm
    end

    def load(rows)
      @load_calls << rows
      [@vm]
    end
  end

  class HddDouble
    attr_reader :calls
    # fog's drive carries the file path; the rollback folder keeper decides
    # on it, so a double of that drive answers it too.
    attr_accessor :path, :id

    def initialize(index = nil, ledger: [])
      @calls = []
      @ledger = ledger
      @path = index ? "C:\\VMs\\#{VM_NAME}\\disk-#{index}.vhdx" : "C:\\VMs\\#{VM_NAME}\\disk.vhdx"
    end

    def destroy(underlying: false)
      @calls << [:destroy, underlying]
      @ledger << [:detach, path]
    end
  end

  # fog's hard-drive collection as the volume path finds it: the rows New-VM
  # leaves (or the test pre-seeds) plus whatever the attach adds. The
  # attach-failure injector leaves the VHD file on disk with no drive row —
  # exactly the gap the rollback's VHD cleanup must cover.
  class HardDrivesDouble
    include Enumerable

    attr_reader :calls, :drives
    attr_accessor :fail_create

    def initialize(drives, ledger: [])
      @drives = drives
      @calls = []
      @ledger = ledger
      @fail_create = false
    end

    def each(&block)
      @drives.each(&block)
    end

    def create(**kwargs)
      if @fail_create
        @fail_create = false
        raise 'the attach failed'
      end

      @calls << kwargs
      hdd = HddDouble.new(nil, ledger: @ledger)
      hdd.path = kwargs[:vhd]&.path || kwargs[:path]
      @drives << hdd
      hdd
    end
  end

  # fog's VHD collection as the volume path finds it: create answers a row
  # with the path fog's build_vhd_path composes (the machine-named disk
  # folder), and destroy records the file deletion the rollback owes.
  class VhdsDouble
    attr_reader :built
    attr_accessor :fail_destroys

    def initialize(ledger: [])
      @built = []
      @ledger = ledger
      @fail_destroys = false
    end

    # fog's collection shape: one attributes hash, positional.
    def create(attributes = {})
      vhd = VhdDouble.new(basename: attributes[:basename], size: attributes[:size], ledger: @ledger)
      vhd.raise_on_destroy = @fail_destroys
      @built << vhd
      vhd
    end
  end

  class VhdDouble
    attr_reader :basename, :size, :path, :destroys
    attr_accessor :raise_on_destroy

    def initialize(basename:, size:, ledger: [])
      @basename = basename
      @size = size
      @path = "C:\\VMs\\#{VM_NAME}\\#{basename}.vhdx"
      @ledger = ledger
      @destroys = 0
      @raise_on_destroy = false
    end

    def destroy
      raise 'the VHD delete failed' if @raise_on_destroy

      @destroys += 1
      @ledger << [:vhd_delete, basename]
      true
    end
  end

  # fog's adapter as the create path finds it: the legacy row New-VM leaves
  # behind, or a fresh row for an extra interface. Every write and the save
  # are recorded in order, so a test can read whether the tulip conversion
  # landed before or after the save — fog composes its convert compound on
  # the change that precedes the save.
  class NicDouble
    attr_accessor :id, :switch_name, :switch_id, :mac, :network_label, :dynamic_mac_address_enabled
    attr_reader :is_legacy, :calls

    def initialize(is_legacy:, persisted:, id: 'nic-1')
      @is_legacy = is_legacy
      @persisted = persisted
      @id = id
      @dynamic_mac_address_enabled = false
      @calls = []
    end

    def is_legacy=(value)
      @calls << [:is_legacy=, value]
      @is_legacy = value
    end

    def persisted?
      @persisted
    end

    def save
      @calls << :save
    end
  end

  # fog's per-machine adapter collection: the shape the edit path reads.
  class NetworkAdaptersDouble
    def initialize(*nics)
      @nics = nics
    end

    delegate :first, to: :@nics

    def new(_attributes = nil)
      NicDouble.new(is_legacy: nil, persisted: false, id: nil)
    end

    def all(_opts = {})
      @nics
    end

    def reload
      @nics
    end
  end

  # The machine the compound answers: enough of the Server interface for
  # create_vm, with the rollback's one shell recorded.
  class VmDouble
    attr_accessor :id, :name, :computer_name, :path, :generation, :network_adapters, :vhds
    # the plugin's fog extension gives every fog server this accessor;
    # a double of that class answers to it too.
    attr_accessor :switch_name_resolver
    attr_reader :calls

    def initialize(ledger: [])
      @ledger = ledger
      @id = VM_GUID
      @name = VM_NAME
      @computer_name = HOST
      @path = "C:\\VMs\\#{VM_NAME}"
      @generation = :BIOS
      @calls = []
      @hard_drives = HardDrivesDouble.new([HddDouble.new(ledger: ledger), HddDouble.new(ledger: ledger)],
                                          ledger: ledger)
      @vhds = VhdsDouble.new(ledger: ledger)
      # New-VM's machine arrives with its one auto-created legacy adapter;
      # the edit-path tests replace this with a recording double.
      @network_adapters = NetworkAdaptersDouble.new(NicDouble.new(is_legacy: true, persisted: true))
    end

    def clustered?
      false
    end

    # The compound-era machine carries the answer's id from birth: it is
    # persisted the moment the create answers.
    def persisted?
      @id.to_s.present?
    end

    # The fused teardown: the rollback's one shell — role, stop, unregister
    # and this call's own disk files, with the folder verdict the script's.
    def teardown(**kwargs)
      @calls << [:teardown, kwargs]
      @ledger << [:vm_teardown, kwargs]
    end

    def hard_drives
      @calls << :hard_drives
      @hard_drives
    end
  end

  # Captures the log lines the strand record is asserted on.
  class LogRecorder
    attr_reader :warnings

    def initialize
      @warnings = []
    end

    def warn(message)
      @warnings << message.to_s
    end

    def error(message); end

    def info(message); end

    def debug(message); end
  end

  def setup
    unless FOREMAN_BOOT || (defined?(Rails) && Rails.application)
      skip 'Needs a booted Foreman (rake test:plugins): these cover model-level gate semantics.'
    end
    begin
      require 'mocha/minitest'
    rescue LoadError
      skip 'mocha is not available outside the Foreman bundle.'
    end
  end

  # A CR whose gate is fully live: nothing between create_vm and the fog
  # double is stubbed except the form-path validations (pinned by the the contract
  # suite) and the name the endpoint gives itself. The hypervisor name differs
  # in case from the machine's computer name on purpose: the self rung is
  # case-insensitive, and every green create in this file proves it.
  def build_cr(fog: GateFog.new, vm: VmDouble.new, host_name: HOST.upcase, url: "http://#{HOST}:5985/wsman")
    fog.servers_default = ServersDouble.new(vm)
    cr = ForemanHyperv::Hyperv.new(name: 'test-cr', url: url, user: 'u', password: 'p')
    cr.stubs(:client).returns(fog)
    cr.stubs(:hypervisor).returns(stub('hypervisor', name: host_name,
                                                     virtual_machine_path: 'C:\\VMs',
                                                     virtual_hard_disk_path: 'C:\\VMs\\Virtual hard disks',
                                                     mac_address_minimum: '00:15:5D:00:00:00',
                                                     mac_address_maximum: '00:15:5D:FF:FF:FF'))
    cr.stubs(:validate_interfaces)
    cr.stubs(:validate_volumes)
    [cr, fog, vm]
  end

  def leg(result, type = nil)
    { 'result' => result, 'type' => type }
  end

  # The service-probe leg: the Get-Service answer with its status and start
  # type, exactly the shape ConvertTo-Json produces from the script's token.
  def service_probe(result, status = nil, start_type = 'Manual', type = nil)
    { 'result' => result, 'status' => status, 'startType' => start_type, 'type' => type }
  end

  def create_attrs(extra = {})
    {
      name: VM_NAME,
      start: '0',
      generation: 2,
      memory_startup: '1024',
      processor_count: '1',
      dynamic_memory_enabled: '0',
      notes: 'gate tests'
    }.merge(extra)
  end

  # The fog answers of a clean stand-alone host: no membership rows (the 1359
  # fault a not-joined machine raises) and the combined pre-flight
  # answering a stopped service beside its service record, with both markers
  # answering the not-found exception.
  def allow_standalone(fog)
    fog.wql_error = WinRM::WinRMWSManFault.new(
      'WSMan Fault: [WSMAN ERROR CODE: 1359]', ForemanHyperv::Hyperv::WIRE_CODE_CLUSTER_UNAVAILABLE
    )
    fog.service_out = pre_flight_tok
    fog
  end

  # --- arm (a): the classifier --------------------------------------------------

  def test_arm_a_pins_the_query_string_and_the_namespace
    cr, fog, _vm = build_cr(fog: allow_standalone(GateFog.new))

    assert_equal :not_clustered, cr.send(:cluster_membership_state)
    assert_equal [['SELECT Name FROM MSCluster_Cluster', 'root/mscluster']], fog.wql_calls,
                 'arm (a) is exactly the reviewed query on the reviewed namespace, fog appending the /* itself'
  end

  def test_a_cluster_row_answers_clustered_before_any_marker
    fog = GateFog.new
    fog.wql_rows = { name: 'hv-cluster' }
    cr, _fog, _vm = build_cr(fog: fog)

    assert_equal :clustered, cr.send(:cluster_membership_state)
    assert_empty fog.cmd_calls, 'a clustered reading is refused before any marker is asked'
  end

  def test_the_feature_absent_wire_code_reads_as_not_clustered
    fog = allow_standalone(GateFog.new)
    fog.wql_error = WinRM::WinRMWMIError.new(
      'Invalid class', ForemanHyperv::Hyperv::WIRE_CODE_FEATURE_ABSENT
    )
    cr, _fog, _vm = build_cr(fog: fog)

    assert_equal :not_clustered, cr.send(:cluster_membership_state)
  end

  def test_other_wire_codes_and_other_error_classes_are_indeterminate
    fog = allow_standalone(GateFog.new)
    cr, _fog, _vm = build_cr(fog: fog)

    [
      WinRM::WinRMWSManFault.new('other fault', 1358),
      WinRM::WinRMWMIError.new('Invalid class', 2_150_858_799),
      WinRM::WinRMAuthorizationError.new,
      EOFError.new('the WinRM receive died')
    ].each do |error|
      fog.wql_error = error
      assert_equal :indeterminate, cr.send(:cluster_membership_state), "#{error.class} says nothing about membership"
      assert_empty fog.cmd_calls, 'an unreadable classifier is refused before the markers'
    end
  end

  def test_a_provider_answering_rows_without_a_name_is_indeterminate
    fog = allow_standalone(GateFog.new)
    fog.wql_error = nil
    fog.wql_rows = { name: '' }
    cr, _fog, _vm = build_cr(fog: fog)

    assert_equal :indeterminate, cr.send(:cluster_membership_state)
  end

  # --- B2: the combined pre-flight's marker legs ---------------------------------

  # A marker pair, in the shape the one pre-flight reply carries them.
  def token_with(params: leg('absent', ITEM_NOT_FOUND), clusdb: leg('absent', ITEM_NOT_FOUND))
    { 'params' => params, 'clusdb' => clusdb }
  end

  # The whole pre-flight answer: one JSON line, every leg the reader requires.
  def pre_flight_tok(service: service_probe('present', 'Stopped'), svc: leg('present'),
                     cdir: leg('absent'), params: leg('absent', ITEM_NOT_FOUND),
                     clusdb: leg('absent', ITEM_NOT_FOUND))
    ShellOut.new(Fog::JSON.encode('service' => service, 'svc' => svc, 'cdir' => cdir,
                                  'params' => params, 'clusdb' => clusdb), '', 0)
  end

  def test_the_pre_flight_script_names_the_open_read_primitives_and_the_full_exception_classes
    cr, _fog, _vm = build_cr

    script = cr.send(:cluster_service_read_script)

    assert_includes script,
                    "Get-ItemProperty -LiteralPath 'HKLM:\\SYSTEM\\CurrentControlSet" \
                    "\\Services\\ClusSvc\\Parameters' -ErrorAction Stop"
    assert_includes script,
                    "Get-Content -LiteralPath 'C:\\Windows\\Cluster\\CLUSDB' " \
                    '-TotalCount 1 -ErrorAction Stop'
    refute_includes script, 'Test-Path', 'the named primitive is an open/read, never an existence check'
    assert_includes script, 'catch [System.Management.Automation.ItemNotFoundException]',
                    'the only absent branch is the not-found exception'
    assert_includes script, 'catch [System.Security.SecurityException]'
    assert_includes script, 'catch [System.UnauthorizedAccessException]'
    assert_includes script, 'catch [System.IO.IOException]'
    assert_includes script, '$_.Exception.GetType().FullName',
                    'the full exception class name rides every token for the row-(v) assertions'
    assert_includes script, 'ConvertTo-Json -Compress'
    params_line = script.lines.find { |line| line.include?('ClusSvc\\Parameters') }
    refute_includes params_line, '-TotalCount', 'the registry read has no content count'
  end

  # result → the gate answer one marker leg forces; the pair question stays
  # pinned because both legs ride the same verdict.
  MARKER_LEG_BRANCHES = {
    'present' => :clustered,
    'denied' => :indeterminate,
    'unreadable' => :indeterminate
  }.freeze

  def test_every_marker_leg_branch_reads_as_expected
    cr, _fog, _vm = build_cr

    MARKER_LEG_BRANCHES.each do |result, expected|
      assert_equal expected, cr.send(:markers_verdict, token_with(params: leg(result, 'Some.Exception'))),
                   "the registry marker answered #{result}"
      assert_equal expected, cr.send(:markers_verdict, token_with(clusdb: leg(result, 'Some.Exception'))),
                   "the CLUSDB marker answered #{result}"
    end

    assert_nil cr.send(:markers_verdict, token_with), 'both markers absent clears the marker question'
  end

  # One reply that is not the documented shape — empty, whitespace, not JSON,
  # a JSON missing legs, or fog raising at all — is no answer, and no answer
  # is a refusal, never a silent pass.
  def test_short_of_a_well_formed_token_is_always_indeterminate
    cr, fog, _vm = build_cr

    [
      ShellOut.new('', '', 0),                                                # fog's nil-on-empty-stdout shape
      ShellOut.new('   ', '', 0),                                             # whitespace is not an answer either
      ShellOut.new('Get-Content : boom', '', 0),                              # not JSON
      ShellOut.new('{"service":{"result":"present"}}', '', 0),                # JSON missing every other leg
      RuntimeError.new('the WinRM receive timed out with partial stdout')     # fog raising at all
    ].each_with_index do |out, index|
      fog.service_out = out
      assert_nil cr.send(:combined_pre_flight_token, nil), "branch #{index}"
      assert_equal :indeterminate, cr.send(:cluster_service_state), "branch #{index} decides nothing"
    end
  end

  def test_the_gate_needs_both_markers_absent_and_acts_on_nothing_else
    fog = allow_standalone(GateFog.new)
    cr, _fog, vm = build_cr(fog: fog)

    fog.service_out = pre_flight_tok
    assert_equal :standalone, cr.send(:standalone_destroy_state, vm), 'both absent proves stand-alone'

    fog.service_out = pre_flight_tok(clusdb: leg('present'))
    assert_equal :clustered, cr.send(:standalone_destroy_state, vm),
                 'a concordant not-clustered classifier does not outrank a present marker'

    fog.service_out = pre_flight_tok(clusdb: leg('denied', 'System.Security.SecurityException'))
    assert_equal :indeterminate, cr.send(:standalone_destroy_state, vm), 'a denied read is not an absent read'

    fog.service_out = pre_flight_tok(params: leg('present'))
    assert_equal :clustered, cr.send(:standalone_destroy_state, vm),
                 'the same holds mirrored on the registry marker'
  end

  # --- the self rung -------------------------------------------------------------

  # The compound-era identity ladder: a named target that is not the endpoint
  # itself routes through the node ladder (override or cluster discovery) —
  # and a computer the endpoint has not seen is refused BEFORE anything is
  # sent: the placement gate answers first, the compound never runs. (The old
  # self-rung check read the built machine's own identity; the compound names
  # the machine itself, so the refusal's home is the gate, not the answer.)
  def test_a_target_the_endpoint_has_not_seen_is_refused_before_anything_is_sent
    fog = allow_standalone(GateFog.new)
    cr, fog, _vm = build_cr(fog: fog)

    error = assert_raises(ForemanHyperv::OperationRefused) do
      cr.create_vm(create_attrs(computer_name: 'node2.lab.example.com'))
    end

    assert_includes error.message, 'Refusing to place a machine',
                    'the placement gate refuses a computer the endpoint has not seen'
    assert_includes error.message, 'nothing was asked of the host',
                    'the refusal lands before the compound: nothing was sent'
    assert_empty fog.compound_calls, 'nothing reached the host: the gate refused first'
  end

  # A create that asks no identity rides the name the endpoint gives itself:
  # the machine's identity is the endpoint's own answer, never a guess.
  def test_a_machine_without_a_computer_name_rides_the_endpoint_s_own_name
    fog = allow_standalone(GateFog.new)
    cr, _fog, _vm = build_cr(fog: fog)

    cr.create_vm(create_attrs(computer_name: '   '))

    assert_equal HOST.upcase, fog.compound_calls.first[:computer_name],
                 'a create that asks no identity rides the name the endpoint gives itself'
  end

  def test_an_endpoint_that_cannot_name_itself_is_refused
    fog = allow_standalone(GateFog.new)
    cr, _fog, vm = build_cr(fog: fog)
    cr.stubs(:hypervisor).raises(Fog::Hyperv::Errors::PSError.new(ShellOut.new('', 'gone', 1), 'Get-VMHost'))

    # computer_name is carried in the attrs, and an endpoint that cannot name
    # itself cannot answer the membership read that PROTECTS placement either:
    # the refusal is the fail-closed placement one — before the self rung can
    # even be consulted — and nothing reaches the host either way.
    error = assert_raises(ForemanHyperv::OperationRefused) do
      cr.create_vm(create_attrs(computer_name: vm.computer_name))
    end
    assert_includes error.message, 'Refusing to choose a placement target'
    assert_empty fog.compound_calls, 'nothing reached the host'
  end

  # --- create_vm through the opened gate --------------------------------------------

  def test_a_standalone_create_runs_and_the_start_is_honored
    fog = allow_standalone(GateFog.new)
    cr, fog, vm = build_cr(fog: fog)

    result = cr.create_vm(create_attrs(start: '1'))

    assert_same vm, result
    assert_equal 1, fog.compound_calls.size, 'the machine is composed in the one compound'
    assert_equal VM_NAME, fog.compound_calls.first[:name]
    assert_equal true, fog.compound_calls.first[:start],
                 'the create’s start flag rides the one script — no separate power step'
    assert_empty fog.fog_calls_named(:remove_item, :remove_vm), 'nothing destructive went out'
  end

  def test_a_blank_name_is_refused_before_any_call
    ['', ' ', '.example.com'].each do |name|
      cr, = build_cr
      cr.expects(:client).never
      error = assert_raises(ForemanHyperv::OperationRefused, name.inspect) { cr.create_vm(create_attrs(name: name)) }
      assert_includes error.message, 'needs a name'
    end
  end

  # The power gate: foreman_bootdisk mounts the ISO at queue prio 900, a
  # running machine refuses the DVD write, and core's own setComputePowerUp
  # (prio 1000) boots the machine after that attach. create is the prio-3
  # step and must leave the machine off — the start flag travels to core's
  # 1000, not to this call. provision_method rides in on core's
  # host_compute_attrs merge, exactly as the live create delivers it.
  def test_a_bootdisk_create_leaves_the_machine_off_even_when_start_was_asked
    fog = allow_standalone(GateFog.new)
    cr, fog, _vm = build_cr(fog: fog)

    cr.create_vm(create_attrs(start: '1', provision_method: 'bootdisk'))

    assert_equal 1, fog.compound_calls.size, 'the machine was still composed'
    assert_equal false, fog.compound_calls.first[:start],
                 'a bootdisk machine sleeps until the ISO is mounted: the compound carries no start'
    assert_empty fog.fog_calls_named(:start_vm), 'no power step left the plugin'
  end

  # rollback: a compound create that stopped mid-script answers FOG_ERROR
  # with the machine's id — the rollback's only fact. One fused teardown
  # brings the partial machine and THIS call's own disk files down, in row
  # order; the folder verdict is the script's, and a partial machine never
  # owes the underlying store. New-VHD creates a new file or fails — it
  # never adopts — so every VHD this call named is provably its own.
  TWO_DISKS = {
    '0' => { basename: 'disk-a', size_bytes: 1024 },
    '1' => { basename: 'disk-b', size_bytes: 2048 }
  }.freeze

  def test_a_partial_machine_from_a_failed_compound_rolls_back_in_one_fused_teardown
    fog = allow_standalone(GateFog.new)
    fog.compound_reply = { error: 'FOG_ERROR', step: 'disk', vm_id: VM_GUID,
                           message: 'New-VHD refused the second disk' }
    cr, _fog, vm = build_cr(fog: fog)
    cr.unstub(:validate_volumes)

    error = assert_raises(Fog::Hyperv::Errors::ServiceError) do
      cr.create_vm(create_attrs(volumes_attributes: TWO_DISKS))
    end

    assert_includes error.message, 'the disk step', 'the answer names the failing step'
    assert_includes error.message, 'New-VHD refused the second disk'
    teardown = vm.calls.find { |call| call.is_a?(Array) && call.first == :teardown }
    assert teardown, 'the partial machine comes down'
    assert_equal ["C:\\VMs\\#{VM_NAME}\\disk-a.vhdx", "C:\\VMs\\#{VM_NAME}\\disk-b.vhdx"],
                 teardown.last[:delete_vhd_paths],
                 'this call’s own disk files, in row order'
    assert_equal false, teardown.last[:underlying],
                 'a partial machine never owes the underlying store'
    assert_equal false, teardown.last[:remove_cluster_role],
                 'no role went on a machine that never finished'
  end

  # New-VHD creates a new file or fails — it never adopts — so every VHD this
  # call named is provably its own, whatever step the script died at: the
  # teardown names them all, and the script's own guards skip the files the
  # failing step never built.
  def test_an_early_step_failure_still_names_this_calls_disks_the_scripts_guard_owns
    fog = allow_standalone(GateFog.new)
    fog.compound_reply = { error: 'FOG_ERROR', step: 'firmware', vm_id: VM_GUID,
                           message: 'Set-VMFirmware refused the TPM template' }
    cr, _fog, vm = build_cr(fog: fog)
    cr.unstub(:validate_volumes)

    assert_raises(Fog::Hyperv::Errors::ServiceError) do
      cr.create_vm(create_attrs(volumes_attributes: { '0' => { basename: 'disk-a', size_bytes: 1024 } }))
    end

    teardown = vm.calls.find { |call| call.is_a?(Array) && call.first == :teardown }
    assert_equal ["C:\\VMs\\#{VM_NAME}\\disk-a.vhdx"], teardown.last[:delete_vhd_paths],
                 'the named row rides the teardown even though the disk step never ran'
  end

  # A blank vm_id means the machine never came to be: there is nothing to
  # roll back, and a teardown asked for nothing would delete a folder that
  # holds nothing this call made.
  def test_a_blank_vm_id_means_the_machine_never_was_and_nothing_rolls_back
    fog = allow_standalone(GateFog.new)
    fog.compound_reply = { error: 'FOG_ERROR', step: 'vm', vm_id: '', message: 'New-VM refused' }
    cr, _fog, vm = build_cr(fog: fog)

    assert_raises(Fog::Hyperv::Errors::ServiceError) { cr.create_vm(create_attrs) }

    assert_empty vm.calls, 'no machine, no teardown: the refusal is the whole story'
  end

  # The stop guard's home moved into the script: the fused teardown is ONE
  # shell that stops, removes and decides the folder itself. The plugin owes
  # no separate stop or destroy dance, and reads no machine state to decide
  # one — the same shell comes down whether the machine was Off or not.
  def test_the_rollback_is_one_fused_shell_and_never_a_separate_stop_or_destroy
    fog = allow_standalone(GateFog.new)
    fog.compound_reply = { error: 'FOG_ERROR', step: 'vm', vm_id: VM_GUID, message: 'New-VM refused' }
    cr, _fog, vm = build_cr(fog: fog)

    assert_raises(Fog::Hyperv::Errors::ServiceError) { cr.create_vm(create_attrs) }

    assert_not vm.calls.any? { |call| call.is_a?(Array) && %i[stop destroy start].include?(call.first) },
               'the plugin owes no separate lifecycle step: the fused script is the one shell'
    assert_equal 1, vm.calls.count { |call| call.is_a?(Array) && call.first == :teardown },
                 'exactly one teardown, whatever state the machine was in'
  end

  # A rollback that cannot finish must never become the error the caller
  # sees: the compound's own answer is the failure the caller owns, and the
  # rollback's own failure is a warning, not a mask.
  def test_a_rollback_that_raises_masks_nothing_and_the_create_error_survives
    fog = allow_standalone(GateFog.new)
    fog.compound_reply = { error: 'FOG_ERROR', step: 'vm', vm_id: VM_GUID, message: 'New-VM refused' }
    cr, _fog, vm = build_cr(fog: fog)
    cr.stubs(:logger).returns(LogRecorder.new)
    vm.stubs(:teardown).raises(Fog::Hyperv::Errors::PSError.new(ShellOut.new('', 'gone', 1), 'Remove-VM'))

    error = assert_raises(Fog::Hyperv::Errors::ServiceError) { cr.create_vm(create_attrs) }

    assert_includes error.message, 'New-VM refused',
                    'the compound’s own answer is the one the caller sees'
  end

  # --- the TPM flag answers the caller's spelling (create half) -----------------

  def test_a_tpm_flag_that_answers_true_builds_the_tpm_at_the_compound
    [true, '1'].each do |spelling|
      fog = allow_standalone(GateFog.new)
      cr, _fog, _vm = build_cr(fog: fog)

      cr.create_vm(create_attrs(tpm_enabled: spelling))

      assert_equal true, fog.compound_calls.last[:tpm_enabled], "#{spelling.inspect} must build the TPM"
    end
  end

  def test_tpm_is_left_alone_unless_the_flag_answers_true
    [false, '0', nil].each do |spelling|
      fog = allow_standalone(GateFog.new)
      cr, _fog, _vm = build_cr(fog: fog)
      attrs = create_attrs
      attrs[:tpm_enabled] = spelling unless spelling.nil?

      cr.create_vm(attrs)

      refute fog.compound_calls.last[:tpm_enabled], "#{spelling.inspect} must not build a TPM"
    end
  end

  # --- the volume basename gate (create half) ------------------------------------

  def test_a_traversing_volume_basename_is_refused_before_anything_is_built
    fog = allow_standalone(GateFog.new)
    cr, _fog, _vm = build_cr(fog: fog)
    cr.unstub(:validate_volumes)

    error = assert_raises(Foreman::Exception) do
      cr.create_vm(create_attrs(volumes_attributes: { '0' => { basename: '..\\..\\evil', size_bytes: 1024 } }))
    end

    assert_includes error.message, 'plain file name'
    assert_empty fog.compound_calls, 'nothing reached the host: the refusal is the gate\'s own'
  end

  def test_an_fqdn_named_volume_still_creates
    fog = allow_standalone(GateFog.new)
    cr, _fog, _vm = build_cr(fog: fog)
    cr.unstub(:validate_volumes)

    cr.create_vm(create_attrs(volumes_attributes: { '0' => { basename: 'web01.example.com-disk1',
                                                             size_bytes: 1024 } }))

    assert_equal 1, fog.compound_calls.size, 'the guard refuses traversal, not honest dots'
  end

  # --- the edit path's VHD cleanup: this call's files are this call's to delete --

  def test_an_edit_attach_failure_deletes_the_new_vhd
    vm = VmDouble.new
    cr, = build_cr(fog: allow_standalone(GateFog.new), vm: vm)
    vm.hard_drives.fail_create = true

    assert_raises(RuntimeError) do
      cr.send(:update_volumes, vm, volumes_attributes: { '0' => { basename: 'disk-a', size_bytes: 1024 } })
    end

    assert_equal 1, vm.vhds.built.size
    assert_equal 1, vm.vhds.built.first.destroys, 'the unattached file is this call\'s to delete'
  end

  # --- the create path's NIC shaping (the full create, not the seam) -------------

  # The compound made the NIC shaping structural: the requested adapters ride
  # the one script's Add, and the script REPLACES the pre-created legacy NIC
  # when the caller names adapters — no post-create conversion, no second
  # pass. What the create owes is the intent: the row carries the explicit
  # legacy boolean (never the form string) and the switch translation, and
  # hyperv_nic_convert_test pins the mapping itself.
  def test_a_create_rides_its_interface_intent_in_the_compound_adapter_row
    fog = allow_standalone(GateFog.new)
    cr, _fog, _vm = build_cr(fog: fog)

    cr.create_vm(create_attrs(generation: 1, provision_method: 'bootdisk',
                              interfaces_attributes: { '0' => { switch_name: 'External', is_legacy: '0' } }))

    rows = fog.compound_calls.last[:network_adapters]
    assert_equal 1, rows.size, 'the requested adapter is the machine’s one adapter'
    assert_equal 'External', rows.first[:switch_name], 'the switch translation rides the row'
    assert_equal false, rows.first[:is_legacy], 'the explicit intent rides the Add as a boolean'
  end

  def test_a_private_vlan_is_refused_before_anything_is_built
    fog = allow_standalone(GateFog.new)
    cr, = build_cr(fog: fog)

    assert_raises(Foreman::Exception) do
      cr.create_vm(create_attrs(interfaces_attributes: { '0' => { vlan_operation_mode: 'Private' } }))
    end

    assert_empty fog.compound_calls
  end

  def test_a_create_sends_the_mac_foreman_registered
    fog = allow_standalone(GateFog.new)
    cr, = build_cr(fog: fog)

    cr.create_vm(create_attrs(interfaces_attributes: { '0' => { mac: '00:16:3e:aa:bb:cc' }, '1' => {} }))

    macs = fog.compound_calls.last[:network_adapters].pluck(:static_mac_address)
    assert_equal '00163EAABBCC', macs.first
    assert_match(/\A\h{12}\z/, macs.last, 'an adapter without a MAC still gets a static one')
  end

  # --- the strand record ------------------------------------------------------------

  def test_the_strand_record_is_written_to_the_log_once_with_the_answer_it_lacks
    fog = allow_standalone(GateFog.new)
    cr, _fog, vm = build_cr(fog: fog)
    log = LogRecorder.new
    cr.stubs(:logger).returns(log)

    cr.send(:record_role_strand, vm, nil)

    strand_lines = log.warnings.grep(/cluster role strand/)
    assert_equal 1, strand_lines.size, 'the strand is on the log exactly once'
    assert_includes strand_lines.first, VM_GUID.to_s
    assert_includes strand_lines.first, 'readback-empty',
                    'with no send error the record says the readback never answered'
  end

  # A volume the UI marked for removal before the machine existed never
  # reaches New-VHD: the old code built every row it was handed, and a
  # removed row with cleared fields asked for a blank-named disk mid-create
  # and rolled the whole machine back.
  def test_a_create_skips_volume_rows_marked_for_removal
    fog = allow_standalone(GateFog.new)
    cr, _fog, _vm = build_cr(fog: fog)
    cr.unstub(:validate_volumes)

    cr.create_vm(create_attrs(volumes_attributes: {
                                '0' => { basename: 'disk-a', size_bytes: 1024 },
                                '1' => { basename: '', size_bytes: 0, _delete: '1' },
                                '2' => { basename: 'disk-c', size_bytes: 1024, _destroy: '1' },
                                '3' => { basename: 'disk-d', size_bytes: 1024, _delete: true }
                              }))

    paths = fog.compound_calls.last[:hard_drives].pluck(:path)
    assert_equal ["C:\\VMs\\#{VM_NAME}\\disk-a.vhdx"], paths,
                 'the surviving row is the only disk the machine gets'
  end

  # The same rule on the NIC path: a removed row never joins the machine —
  # the requested adapters ride the compound's Add, and the script replaces
  # the pre-created one; no adapter is configured or minted per row.
  def test_a_create_skips_interface_rows_marked_for_removal
    fog = allow_standalone(GateFog.new)
    cr, _fog, _vm = build_cr(fog: fog)

    cr.create_vm(create_attrs(interfaces_attributes: {
                                '0' => { switch_name: 'vSwitch0' },
                                '1' => { switch_name: 'vSwitch1', _destroy: '1' }
                              }))

    rows = fog.compound_calls.last[:network_adapters]
    assert_equal 1, rows.size, 'the removed row never joins the machine'
    assert_equal 'vSwitch0', rows.first[:switch_name], 'the surviving row rides the Add'
  end

  def test_a_create_drops_memory_bounds_when_dynamic_memory_is_disabled
    fog = allow_standalone(GateFog.new)
    cr, _fog, _vm = build_cr(fog: fog)

    cr.create_vm(create_attrs(dynamic_memory_enabled: '0', memory_minimum: '536870912',
                              memory_maximum: '17179869184'))

    call = fog.compound_calls.last
    assert_equal false, call[:dynamic_memory_enabled]
    assert_nil call[:memory_minimum]
    assert_nil call[:memory_maximum]
  end
end
