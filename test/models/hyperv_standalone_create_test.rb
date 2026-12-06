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
    attr_accessor :wql_rows, :wql_error, :service_out, :servers_default
    attr_reader :wql_calls, :cmd_calls, :fog_calls

    def initialize
      @wql_calls = []
      @cmd_calls = []
      @fog_calls = []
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

  # fog's servers collection: records what the create asked the model to be.
  class ServersDouble
    attr_reader :new_calls

    def initialize(vm)
      @vm = vm
      @new_calls = []
    end

    def new(attributes = nil)
      @new_calls << attributes
      @vm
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

  # fog's per-machine adapter collection: the shape create_interfaces reads.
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

  # The machine fog's servers.new builds: enough of the Server interface for
  # create_vm, with every lifecycle step recorded — including the underlying
  # argument the rollback must never set true.
  # The security collection exactly as create_vm's TPM branch drives it.
  class SecurityDouble
    attr_accessor :tpm_enabled
    attr_reader :key_protector, :saves

    def initialize
      @saves = 0
    end

    def change_key_protector(mode)
      @key_protector = mode
    end

    def save
      @saves += 1
    end
  end

  class VmDouble
    attr_accessor :id, :name, :computer_name, :path, :generation, :network_adapters, :state, :secure_boot_enabled, :vhds
    # the plugin's fog extension gives every fog server this accessor;
    # a double of that class answers to it too.
    attr_accessor :switch_name_resolver
    attr_reader :calls, :security

    def initialize(ledger: [])
      @ledger = ledger
      @id = VM_GUID
      @name = VM_NAME
      @computer_name = HOST
      @path = "C:\\VMs\\#{VM_NAME}"
      @generation = :BIOS
      # New-VM answers the machine stopped; the create's start flag is the
      # plugin's decision, and the rollback's stop guard reads this.
      @state = :Off
      @security = SecurityDouble.new
      @calls = []
      @persisted = false
      @hard_drives = HardDrivesDouble.new([HddDouble.new(ledger: ledger), HddDouble.new(ledger: ledger)],
                                          ledger: ledger)
      @vhds = VhdsDouble.new(ledger: ledger)
      # New-VM's machine arrives with its one auto-created legacy adapter;
      # the create tests replace this with a recording double when they watch
      # the NIC path.
      @network_adapters = NetworkAdaptersDouble.new(NicDouble.new(is_legacy: true, persisted: true))
    end

    def clustered?
      false
    end

    def create(*args)
      @calls << [:create, args]
      @persisted = true
    end

    def persisted?
      @persisted
    end

    def start
      @calls << :start
    end

    def stop(**kwargs)
      @calls << [:stop, kwargs]
    end

    def destroy(underlying: false)
      @calls << [:destroy, underlying]
      @ledger << [:vm_destroy, underlying]
    end

    def hard_drives
      @calls << :hard_drives
      @hard_drives
    end

    def placement_path=(value)
      @calls << [:placement_path=, value]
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
                                                     virtual_hard_disk_path: 'C:\\VMs\\Virtual hard disks'))
    cr.stubs(:validate_interfaces)
    cr.stubs(:validate_volumes)
    cr.stubs(:create_interfaces)
    cr.stubs(:create_volumes)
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

  def test_a_target_that_is_not_the_endpoint_itself_is_refused_before_anything_is_sent
    fog = allow_standalone(GateFog.new)
    vm = VmDouble.new
    vm.computer_name = 'node2.lab.example.com'
    cr, _fog, vm = build_cr(fog: fog, vm: vm)

    error = assert_raises(ForemanHyperv::OperationRefused) { cr.create_vm(create_attrs) }
    assert_includes error.message, 'the name the endpoint gives itself did not match'
    assert_not_includes vm.calls.map { |call| call.is_a?(Array) ? call.first : call }, :create,
                        'the self rung lands before vm.create: servers.new sent nothing'
  end

  def test_a_machine_without_a_computer_name_is_refused
    fog = allow_standalone(GateFog.new)
    vm = VmDouble.new
    vm.computer_name = nil
    cr, _fog, _vm = build_cr(fog: fog, vm: vm)

    assert_raises(ForemanHyperv::OperationRefused) { cr.create_vm(create_attrs) }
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
    assert_not_includes vm.calls.map { |call| call.is_a?(Array) ? call.first : call }, :create
  end

  # --- create_vm through the opened gate --------------------------------------------

  def test_a_standalone_create_runs_and_the_start_is_honored
    fog = allow_standalone(GateFog.new)
    cr, fog, vm = build_cr(fog: fog)

    result = cr.create_vm(create_attrs(start: '1'))

    assert_same vm, result
    assert_equal 1, fog.servers.new_calls.size
    assert_equal VM_NAME, fog.servers.new_calls.first[:name]
    assert_includes vm.calls, :start
    assert(vm.calls.any? { |call| call.is_a?(Array) && call.first == :create }, 'the machine was created')
    assert_empty fog.fog_calls_named(:remove_item, :remove_vm), 'nothing destructive went out'
  end

  # The power gate: foreman_bootdisk mounts the ISO at queue prio 900, a
  # running machine refuses the DVD write, and core's own setComputePowerUp
  # (prio 1000) boots the machine after that attach. create is the prio-3
  # step and must leave the machine off — the start flag travels to core's
  # 1000, not to this call. provision_method rides in on core's
  # host_compute_attrs merge, exactly as the live create delivers it.
  def test_a_bootdisk_create_leaves_the_machine_off_even_when_start_was_asked
    fog = allow_standalone(GateFog.new)
    cr, fog, vm = build_cr(fog: fog)

    cr.create_vm(create_attrs(start: '1', provision_method: 'bootdisk'))

    assert_not_includes vm.calls, :start, 'a bootdisk machine sleeps until the ISO is mounted'
    assert(vm.calls.any? { |call| call.is_a?(Array) && call.first == :create }, 'the machine was still created')
    assert_empty fog.fog_calls_named(:start_vm), 'no power step left the plugin'
  end

  # rollback: a deterministic failure after the machine exists still rolls
  # back — but scoped to this transaction's own fog objects. Drives detach
  # (underlying: false); the machine is Remove-VM'd without its store
  # (destroy(false)); the folder and file deletes stay refused territory.
  def test_rollback_detaches_drives_and_removes_the_vm_without_underlying_deletes
    fog = allow_standalone(GateFog.new)
    cr, _fog, vm = build_cr(fog: fog)
    boom = RuntimeError.new('the volume create failed')
    cr.stubs(:create_volumes).raises(boom)

    error = assert_raises(RuntimeError) { cr.create_vm(create_attrs) }
    assert_same boom, error

    assert_not_includes vm.calls.map { |call| call.is_a?(Array) ? call.first : call }, :stop,
                        'an OFF machine is not stopped: the guard saves one WinRM round trip ' \
                        'per failed create, and a Stop-VM that raises would mask this very error'
    assert_includes vm.calls, [:destroy, false]
    assert_not_includes vm.calls, [:destroy, true], 'the underlying store is never deleted by a rollback'
    vm.hard_drives.each do |hdd|
      assert_includes hdd.calls, [:destroy, false], 'a rollback detaches; it does not delete the VHDX'
      assert_not_includes hdd.calls, [:destroy, true]
    end
  end

  # The guard's other half: a machine that IS running (after populate_macs_by_restart
  # or a vm.start) still gets its stop — with turn_off, like the other two stop sites.
  def test_a_rollback_stops_a_machine_that_is_not_off
    fog = allow_standalone(GateFog.new)
    cr, _fog, vm = build_cr(fog: fog)
    vm.state = :Running
    cr.stubs(:create_volumes).raises(RuntimeError.new('the volume create failed'))

    assert_raises(RuntimeError) { cr.create_vm(create_attrs) }

    assert_includes vm.calls, [:stop, { turn_off: true }]
  end

  # A stop that cannot run must never become the error the caller sees, and
  # must never skip the teardown: the disks and the machine still come down.
  def test_a_rollback_stop_that_raises_masks_nothing_and_skips_nothing
    fog = allow_standalone(GateFog.new)
    cr, _fog, vm = build_cr(fog: fog)
    vm.state = :Running
    vm.stubs(:stop).raises(Fog::Hyperv::Errors::PSError.new(ShellOut.new('', 'gone', 1), 'Stop-VM'))
    boom = RuntimeError.new('the volume create failed')
    cr.stubs(:create_volumes).raises(boom)

    error = assert_raises(RuntimeError) { cr.create_vm(create_attrs) }

    assert_same boom, error, 'the original create error is the one the caller sees'
    assert_includes vm.calls, [:destroy, false], 'the teardown rides on past the failed stop'
    vm.hard_drives.each { |hdd| assert_includes hdd.calls, [:destroy, false] }
  end

  # --- the TPM flag answers the caller's spelling (create half) -----------------

  def test_a_tpm_flag_that_answers_true_builds_the_tpm_at_uefi_create
    [true, '1'].each do |spelling|
      fog = allow_standalone(GateFog.new)
      cr, _fog, vm = build_cr(fog: fog)
      vm.generation = :UEFI

      cr.create_vm(create_attrs(tpm_enabled: spelling))

      assert_equal true, vm.security.tpm_enabled, "#{spelling.inspect} must build the TPM"
      assert_equal :new, vm.security.key_protector, 'a TPM with no protector gets a fresh key protector'
      assert_equal 1, vm.security.saves
    end
  end

  def test_tpm_is_left_alone_unless_the_flag_answers_true
    [false, '0', nil].each do |spelling|
      fog = allow_standalone(GateFog.new)
      cr, _fog, vm = build_cr(fog: fog)
      vm.generation = :UEFI
      attrs = create_attrs
      attrs[:tpm_enabled] = spelling unless spelling.nil?

      cr.create_vm(attrs)

      assert_nil vm.security.tpm_enabled, "#{spelling.inspect} must not build a TPM"
      assert_equal 0, vm.security.saves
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
    assert_empty fog.servers.new_calls, 'nothing reached the host: the refusal is the gate\'s own'
  end

  def test_an_fqdn_named_volume_still_creates
    fog = allow_standalone(GateFog.new)
    cr, _fog, _vm = build_cr(fog: fog)
    cr.unstub(:validate_volumes)

    cr.create_vm(create_attrs(volumes_attributes: { '0' => { basename: 'web01.example.com-disk1',
                                                             size_bytes: 1024 } }))

    assert_equal 1, fog.servers.new_calls.size, 'the guard refuses traversal, not honest dots'
  end

  # --- the rollback's VHD cleanup: this call's files are this call's to delete --

  TWO_DISKS = {
    '0' => { basename: 'disk-a', size_bytes: 1024 },
    '1' => { basename: 'disk-b', size_bytes: 2048 }
  }.freeze

  # New-VHD creates a new file or fails — it never adopts — so every VHD this
  # call created is provably its own. A failed create used to leave them all
  # on disk, and the retry with the same host name then failed on the leftover
  # file. The ledger pins the ORDER the rescue runs the teardown in.
  def test_a_create_failing_after_two_disks_deletes_both_vhds_in_order
    ledger = []
    vm = VmDouble.new(ledger: ledger)
    cr, = build_cr(fog: allow_standalone(GateFog.new), vm: vm)
    cr.unstub(:validate_volumes)
    cr.unstub(:create_volumes)
    vm.stubs(:start).raises(RuntimeError.new('the start failed'))

    assert_raises(RuntimeError) { cr.create_vm(create_attrs(start: '1', volumes_attributes: TWO_DISKS)) }

    assert_equal %i[detach detach detach detach vhd_delete vhd_delete vm_destroy], ledger.map(&:first),
                 'detach first (an attached file is in use), then the files, then Remove-VM'
    assert_equal %w[disk-a disk-b], ledger.select { |step| step.first == :vhd_delete }.map(&:last)
  end

  def test_a_failure_between_vhd_create_and_attach_deletes_that_vhd
    ledger = []
    vm = VmDouble.new(ledger: ledger)
    cr, = build_cr(fog: allow_standalone(GateFog.new), vm: vm)
    cr.unstub(:validate_volumes)
    cr.unstub(:create_volumes)
    vm.hard_drives.fail_create = true

    assert_raises(RuntimeError) do
      cr.create_vm(create_attrs(volumes_attributes: { '0' => { basename: 'disk-a', size_bytes: 1024 } }))
    end

    assert_equal 1, vm.vhds.built.size, 'the file was created before the attach failed'
    assert_equal %i[detach detach vhd_delete vm_destroy], ledger.map(&:first),
                 'the unattached VHD is the only row-free file the cleanup owes'
  end

  def test_a_vhd_delete_that_raises_masks_nothing_and_still_removes_the_vm
    ledger = []
    vm = VmDouble.new(ledger: ledger)
    cr, = build_cr(fog: allow_standalone(GateFog.new), vm: vm)
    cr.unstub(:validate_volumes)
    cr.unstub(:create_volumes)
    vm.vhds.fail_destroys = true
    vm.stubs(:start).raises(RuntimeError.new('the start failed'))

    error = assert_raises(RuntimeError) do
      cr.create_vm(create_attrs(start: '1', volumes_attributes: { '0' => { basename: 'disk-a', size_bytes: 1024 } }))
    end

    assert_equal 'the start failed', error.message, 'the create error is the one the caller sees'
    assert_equal %i[detach detach detach vm_destroy], ledger.map(&:first),
                 'the failed delete leaves no vhd_delete row, and the VM still comes down'
    assert_includes vm.calls, [:destroy, false]
  end

  def test_the_deleted_vhds_do_not_keep_the_config_folder_alive
    ledger = []
    vm = VmDouble.new(ledger: ledger)
    cr, = build_cr(fog: allow_standalone(GateFog.new), vm: vm)
    cr.unstub(:validate_volumes)
    cr.unstub(:create_volumes)
    # Only this call's VHDs live in the machine folder: with the pre-seeded
    # rows gone, the folder verdict rides ENTIRELY on the exclusion list.
    vm.hard_drives.drives.clear
    vm.stubs(:start).raises(RuntimeError.new('the start failed'))

    assert_raises(RuntimeError) do
      cr.create_vm(create_attrs(start: '1', volumes_attributes: { '0' => { basename: 'disk-a', size_bytes: 1024 } }))
    end

    assert_includes vm.calls, [:destroy, true],
                    'the cached drive row still names the file, but the file is gone: the folder ' \
                    'is empty, and a deleted file must not keep it alive'
  end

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

  FakeSwitch = Struct.new(:name, :id)
  EXTERNAL_GUID = '908ed04b-1960-48b2-9cab-037e9cebf603'

  # The PXE build keeps the machine exactly as New-VM built it: a generation 1
  # guest boots its network media through the legacy adapter fine (that path
  # ships a legacy driver), and converting it without being asked would rewrite
  # hardware the build never requested.
  def test_a_generation_one_pxe_build_keeps_the_pre_created_legacy_adapter
    fog = allow_standalone(GateFog.new)
    cr, _fog, vm = build_cr(fog: fog)
    cr.unstub(:create_interfaces)
    cr.stubs(:switches).returns([FakeSwitch.new('External', EXTERNAL_GUID)])
    nic = NicDouble.new(is_legacy: true, persisted: true)
    vm.network_adapters = NetworkAdaptersDouble.new(nic)

    cr.create_vm(create_attrs(generation: 1,
                              interfaces_attributes: { '0' => { switch_id: EXTERNAL_GUID } }))

    assert_equal true, nic.is_legacy, 'a build never asked to reshape the NIC leaves its shape alone'
    assert_equal 'External', nic.switch_name, 'the write path still lands: only the shape is untouched'
    assert_includes nic.calls, :save
  end

  # The boot disk's media must see the network to fetch its payload, and the
  # tulip driver behind the pre-created legacy NIC is gone from the enterprise
  # installers: the conversion to synthetic rides the create itself, and it
  # must be the change BEFORE the save — fog composes the convert compound
  # from the model's dirty shape at save time.
  def test_a_generation_one_bootdisk_build_makes_the_pre_created_nic_synthetic_before_the_save
    fog = allow_standalone(GateFog.new)
    cr, _fog, vm = build_cr(fog: fog)
    cr.unstub(:create_interfaces)
    cr.stubs(:switches).returns([FakeSwitch.new('External', EXTERNAL_GUID)])
    nic = NicDouble.new(is_legacy: true, persisted: true)
    vm.network_adapters = NetworkAdaptersDouble.new(nic)

    cr.create_vm(create_attrs(generation: 1, provision_method: 'bootdisk',
                              interfaces_attributes: { '0' => { switch_id: EXTERNAL_GUID } }))

    assert_includes nic.calls, [:is_legacy=, false]
    assert_operator nic.calls.index([:is_legacy=, false]), :<, nic.calls.index(:save),
                    'the intent must precede the save: fog converts on this change'
    assert_equal false, nic.is_legacy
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
    cr, _fog, vm = build_cr(fog: fog)
    cr.unstub(:validate_volumes)
    cr.unstub(:create_volumes)

    cr.create_vm(create_attrs(volumes_attributes: {
                                '0' => { basename: 'disk-a', size_bytes: 1024 },
                                '1' => { basename: '', size_bytes: 0, _delete: '1' },
                                '2' => { basename: 'disk-c', size_bytes: 1024, _destroy: '1' }
                              }))

    assert_equal %w[disk-a], vm.vhds.built.map(&:basename),
                 'the surviving row is the only disk the machine gets'
  end

  # The same rule on the NIC path: a removed row never joins the machine —
  # the old code configured the pre-created adapter for it and minted a
  # fresh one for the second row.
  def test_a_create_skips_interface_rows_marked_for_removal
    fog = allow_standalone(GateFog.new)
    cr, _fog, vm = build_cr(fog: fog)
    cr.unstub(:create_interfaces)
    vm.network_adapters.expects(:new).never

    cr.create_vm(create_attrs(interfaces_attributes: {
                                '0' => { switch_name: 'vSwitch0' },
                                '1' => { switch_name: 'vSwitch1', _destroy: '1' }
                              }))

    assert_equal 'vSwitch0', vm.network_adapters.first.switch_name,
                 'the surviving row configures the pre-created adapter'
  end
end
