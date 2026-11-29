# frozen_string_literal: true

require 'test_helper'
require 'active_support/test_case'

# The destroy gate, era-free. A destroy is refused when, and only when, the
# classification reads say INDETERMINATE (a membership, marker, or service-state
# read that did not answer is not a license to delete) or the machine lives on
# another node (the self rung — per-node addressing belongs to the routed
# create, not to a destroy wearing a UUID). A clustered answer is no longer a
# refusal: the machine is un-clustered first — its role released — and then
# deleted, with files and folders kept unless their attribution and the folder
# pre-flight license the delete (those live in the folder/drive suites).
# The service-state read is WDAC/CLM-safe — built-in cmdlets only
# (Get-Service, Get-ItemProperty, Get-Item), no Add-Type and no P/Invoke — so
# app-control hosts answer like every other host; a running or starting
# ClusSvc answers clustered, a denied, unreadable, or unknown shape is
# indeterminate, and so are a present marker and a role the machine reports.
# These need a booted Foreman (compute resources are Active Record), so the
# file looks for the app around the plugin and says so out loud where none
# exists.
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
# The gate's indeterminate class is populated by exactly the WinRM faults this
# suite scripts; fog only requires winrm when a real client connects.
require 'winrm' if FOREMAN_BOOT || (defined?(Rails) && Rails.application)

class HypervStandaloneDestroyTest < ActiveSupport::TestCase
  alias assert_not refute

  VM_NAME = 'plg15c-vm'
  VM_GUID = '94f8b7b0-2a1d-4a1d-9f2e-6c0f1d2e3a4b'
  HOST = 'node-a.example.com'

  ShellOut = Struct.new(:stdout, :stderr, :exitcode)

  ITEM_NOT_FOUND = 'System.Management.Automation.ItemNotFoundException'
  ABSENT = ShellOut.new(
    %({"result":"absent","type":"#{ITEM_NOT_FOUND}"}), '', 0
  ).freeze

  # The gate's three fog commands: the two marker reads carry their paths, and
  # the service-state read carries the P/Invoke name. Routing on those keeps
  # the scripted answers honest about which command asked.
  class GateFog
    attr_accessor :wql_rows, :wql_error, :params_out, :clusdb_out, :service_out, :snapshot_out, :servers_default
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
      out = if script.include?('Get-Service')
              @service_out
            elsif script.include?('CLUSDB')
              @clusdb_out
            elsif script.include?('Get-VMSnapshot')
              # The destroy pre-flight's chain read; the default answer is a
              # machine with no checkpoints, which is what every other test
              # here drives past.
              @snapshot_out.nil? ? ShellOut.new('ABSENT', '', 0) : @snapshot_out
            else
              @params_out
            end
      raise out if out.is_a?(Exception)

      out
    end

    def servers
      @servers_default
    end

    def method_missing(name, *args)
      @fog_calls << [name, args]
      nil
    end

    def respond_to_missing?(name, include_all = false)
      name == :servers || super
    end

    # The role-removal transport: the guard and the removal script ride ONE
    # call, and fog's contract is an empty body on every path. The default
    # answer is that success; a test that means a dirty answer overwrites it.
    attr_accessor :removal_out

    def remove_cluster_virtual_machine_role(id:, computer_name: nil, expected_node: nil, **_options)
      @fog_calls << [:remove_cluster_virtual_machine_role,
                     { id: id, computer_name: computer_name, expected_node: expected_node }]
      raise @removal_out if @removal_out.is_a?(Exception)

      true
    end

    def run_cmdlist(steps, **kwargs)
      @fog_calls << [:run_cmdlist, steps, kwargs]
      out = @removal_out || ShellOut.new('', '', 0)
      raise out if out.is_a?(Exception)

      out
    end

    def fog_calls_named(*names)
      fog_calls.select { |(name, _args)| names.include?(name) }
    end

    # The destroy pre-flight's chain reads, separated from the gate's marker
    # scripts so the marker-counting assertions stay about markers.
    def chain_reads
      cmd_calls.select { |script| script.include?('Get-VMSnapshot') }
    end

    def marker_cmd_calls
      cmd_calls - chain_reads
    end
  end

  # fog's servers collection, including the get the destroy path starts from.
  class ServersDouble
    attr_reader :new_calls, :get_calls

    def initialize(vm)
      @vm = vm
      @new_calls = []
      @get_calls = []
    end

    def all(*_args)
      [@vm].compact
    end

    def new(attributes = nil)
      @new_calls << attributes
      @vm
    end

    def get(id, *_args)
      @get_calls << id
      @vm
    end
  end

  class HddDouble
    attr_reader :calls, :path

    def initialize(name = 'disk')
      @calls = []
      @path = "C:\\VMs\\#{VM_NAME}\\#{name}.vhdx"
    end

    def destroy(underlying: false)
      @calls << [:destroy, underlying]
    end
  end

  # The machine fog's servers.get hands back, with every lifecycle step and
  # every destroy-side argument recorded — including the underlying flags the
  # gate must never set true and the role flag the belt reads. It carries no
  # service, as fog's reads of this machine had none: everything the destroy
  # asks over the wire rides the resource's own fog below.
  class VmDouble
    attr_accessor :id, :name, :computer_name, :path, :clustered, :is_clustered
    attr_reader :calls

    def initialize
      @id = VM_GUID
      @name = VM_NAME
      @computer_name = HOST
      @path = "C:\\VMs\\#{VM_NAME}"
      @clustered = false
      @is_clustered = true
      @calls = []
      @hard_drives = [HddDouble.new('disk-1'), HddDouble.new('disk-2')]
    end

    # The drive doubles without the call-recording side effect, for tests
    # that assert on what each disk was asked.
    def hard_drives_under_test
      @hard_drives
    end

    def service
      nil
    end

    def clustered?
      @clustered
    end

    def stop(**kwargs)
      @calls << [:stop, kwargs]
    end

    def destroy(underlying: false)
      @calls << [:destroy, underlying]
    end

    def hard_drives
      @calls << :hard_drives
      @hard_drives
    end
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

  # The self rung reads the endpoint's own name case-insensitively, on
  # purpose, so the hypervisor answers uppercase.
  def build_cr(fog: GateFog.new, vm: VmDouble.new, host_name: HOST.upcase, url: "http://#{HOST}:5985/wsman")
    fog.servers_default = ServersDouble.new(vm)
    cr = ForemanHyperv::Hyperv.new(name: 'lab-cr', url: url, user: 'u', password: 'p')
    cr.stubs(:client).returns(fog)
    cr.stubs(:hypervisor).returns(stub('hypervisor', name: host_name))
    [cr, fog, vm]
  end

  def tok(result, type = nil)
    type_json = type ? "\"#{type}\"" : 'null'
    ShellOut.new(%({"result":"#{result}","type":#{type_json}}), '', 0)
  end

  # The service-state token, built through the same JSON the machine answers
  # with. The legs keep the shapes fog's ConvertTo-Json produces.
  def service_tok(service:, svc: leg('present'), cdir: leg('present'))
    ShellOut.new(Fog::JSON.encode('service' => service, 'svc' => svc, 'cdir' => cdir), '', 0)
  end

  def leg(result, type = nil)
    { 'result' => result, 'type' => type }
  end

  # The Get-Service probe leg: the answer's result, its status and start type
  # exactly as the script's token strings them, and the exception class when
  # the read did not answer.
  def service_probe(result, status = nil, start_type = 'Manual', type = nil)
    { 'result' => result, 'status' => status, 'startType' => start_type, 'type' => type }
  end

  # The answers of a clean stand-alone host, measured shape for shape: the
  # 1359 fault, both markers not-found, and the ClusSvc service stopped with
  # its service record present — the feature-installed shape the dual markers
  # have already cleared.
  def allow_standalone(fog)
    fog.wql_error = WinRM::WinRMWSManFault.new(
      'WSMan Fault: [WSMAN ERROR CODE: 1359]', ForemanHyperv::Hyperv::WIRE_CODE_CLUSTER_UNAVAILABLE
    )
    fog.params_out = ABSENT
    fog.clusdb_out = ABSENT
    fog.service_out = service_tok(service: service_probe('present', 'Stopped'))
    fog
  end

  # What a clustered answer costs now: the role released through the removal
  # transport, the machine stopped, drives detached without touching files (no
  # storage root was named to attribute them to), and the folder kept because
  # its pre-flight could not run through a machine fog read without a service.
  def assert_un_clustered_then_deleted(vm, fog)
    assert_not_empty fog.fog_calls_named(:remove_cluster_virtual_machine_role),
                     'the clustered role is released before the machine dies'
    assert_includes vm.calls, [:stop, { turn_off: true }]
    vm.hard_drives_under_test.each do |hdd|
      assert_includes hdd.calls, [:destroy, false], 'no file rides a delete the endpoint could not attribute'
    end
    assert_includes vm.calls, [:destroy, false], 'the folder stays: no pre-flight answered through it'
  end

  def destroy_refused(cr, message_fragment)
    error = assert_raises(ForemanHyperv::OperationRefused) { cr.destroy_vm(VM_GUID) }
    assert_includes error.message, message_fragment
    error
  end

  # --- the gate's reading order ----------------------------------------------------

  # The chain question is asked while the machine is intact. The fog-side
  # chain guard refuses the same delete at wire time, but half a teardown in —
  # these pin that this destroy never starts one.
  def test_a_machine_with_checkpoints_is_refused_before_anything_moves
    fog = allow_standalone(GateFog.new)
    cr, _fog, vm = build_cr(fog: fog)
    fog.snapshot_out = ShellOut.new('PRESENT:2', '', 0)

    error = assert_raises(ForemanHyperv::OperationRefused) { cr.destroy_vm(VM_GUID) }

    assert_includes error.message, 'checkpoints'
    assert_equal [], vm.calls, 'the refusal stops the destroy before stop, detach, or delete'
  end

  def test_an_unanswered_checkpoint_read_refuses_the_destroy_too
    fog = allow_standalone(GateFog.new)
    cr, _fog, vm = build_cr(fog: fog)
    fog.snapshot_out = SocketError.new('winrm went away')

    error = assert_raises(ForemanHyperv::OperationRefused) { cr.destroy_vm(VM_GUID) }

    assert_includes error.message, 'checkpoint read did not answer',
                    'a chain that cannot be seen cannot be proven absent'
    assert_equal [], vm.calls
  end

  def test_a_machine_that_reports_a_cluster_role_is_un_clustered_before_it_is_deleted
    fog = allow_standalone(GateFog.new)
    vm = VmDouble.new
    vm.clustered = true
    cr, fog, vm = build_cr(fog: fog, vm: vm)

    cr.destroy_vm(VM_GUID)

    # The machine's own role is the first classification leg: nothing of the
    # endpoint's gate reads is asked once the machine has spoken.
    assert_empty fog.wql_calls
    assert_empty fog.marker_cmd_calls
    assert_un_clustered_then_deleted(vm, fog)
  end

  def test_a_clustered_membership_reading_answers_clustered
    fog = allow_standalone(GateFog.new)
    fog.wql_error = nil
    fog.wql_rows = { name: 'hv-cluster' }
    cr, fog, vm = build_cr(fog: fog)

    cr.destroy_vm(VM_GUID)

    assert_empty fog.marker_cmd_calls, 'a clustered reading decides before any marker is asked'
    assert_un_clustered_then_deleted(vm, fog)
  end

  def test_an_unreadable_membership_read_refuses_before_the_markers
    fog = allow_standalone(GateFog.new)
    fog.wql_error = WinRM::WinRMAuthorizationError.new
    cr, fog, vm = build_cr(fog: fog)

    destroy_refused(cr, 'cluster classification reads did not answer')
    assert_empty fog.cmd_calls
    assert_empty vm.calls
  end

  # A machine whose failover-clustering feature was never installed rejects
  # the membership query's very namespace. The wire code is the generic
  # WBEM failure — it is the sentence refusing the namespace that answers
  # "this machine has no cluster to belong to", and code and sentence
  # together read not-clustered exactly like the measured 1359 shape.
  def test_a_membership_namespace_refusal_with_its_sentence_reads_not_clustered
    fog = allow_standalone(GateFog.new)
    fog.wql_error = WinRM::WinRMWMIError.new(
      '<p:Message>The WS-Management service cannot process the request. ' \
      'The CIM namespace root/mscluster is invalid. </p:Message>',
      ForemanHyperv::Hyperv::WIRE_CODE_NAMESPACE_REFUSED
    )
    cr, _fog, vm = build_cr(fog: fog)

    cr.destroy_vm(VM_GUID)

    assert_includes vm.calls, [:stop, { turn_off: true }]
    assert_includes vm.calls, [:destroy, false], 'the proven stand-alone answer lets the destroy run'
  end

  # The same generic code WITHOUT the sentence says nothing about membership.
  def test_the_namespace_refusal_code_without_its_sentence_stays_indeterminate
    fog = allow_standalone(GateFog.new)
    fog.wql_error = WinRM::WinRMWMIError.new(
      '<p:Message>A generic operation failure.</p:Message>',
      ForemanHyperv::Hyperv::WIRE_CODE_NAMESPACE_REFUSED
    )
    cr, _fog, _vm = build_cr(fog: fog)

    destroy_refused(cr, 'cluster classification reads did not answer')
  end

  # --- the dual markers, destroy side ------------------------------------------------

  def test_a_present_marker_answers_as_a_cluster_compute_resource
    fog = allow_standalone(GateFog.new)
    fog.clusdb_out = tok('present')
    cr, _fog, vm = build_cr(fog: fog)

    # Concordant markers are exactly the d22 maintenance shape: the membership
    # read can answer 1359 while CLUSDB and PARAMS stay present. A cluster
    # compute resource, and the destroy takes the clustered path.
    cr.destroy_vm(VM_GUID)

    assert_un_clustered_then_deleted(vm, fog)
  end

  def test_a_denied_or_unreadable_marker_refuses_as_an_unknown
    %w[denied unreadable].each do |result|
      fog = allow_standalone(GateFog.new)
      fog.params_out = tok(result, 'System.Security.SecurityException')
      cr, _fog, vm = build_cr(fog: fog)

      destroy_refused(cr, 'cluster classification reads did not answer')
      assert_empty vm.calls
    end
  end

  # --- the service-state read ----------------------------------------------------------

  def test_the_service_script_names_its_primitives_and_carries_the_classes
    cr, _fog, _vm = build_cr

    script = cr.send(:cluster_service_read_script)

    assert_includes script, 'Get-Service -Name ClusSvc -ErrorAction Stop'
    assert_not_includes script, 'Add-Type', 'no compiled code: app-control hosts must answer like every host'
    assert_not_includes script, 'clusapi.dll', 'the P/Invoke is gone: WDAC and CLM hosts block Add-Type'
    assert_includes script, 'Status.ToString()'
    assert_includes script, 'StartType.ToString()'
    assert_includes script, "Get-ItemProperty -LiteralPath 'HKLM:\\SYSTEM\\CurrentControlSet\\Services\\ClusSvc'"
    assert_includes script, "Get-Item -LiteralPath 'C:\\Windows\\Cluster'"
    assert_not_includes script, 'Test-Path', 'every store is opened through the named primitive'
    assert_includes script, 'catch [Microsoft.PowerShell.Commands.ServiceCommandException]',
                    'absent is only ever the not-found exception the cmdlet raises'
    2.times do
      assert_includes script, 'catch [System.Management.Automation.ItemNotFoundException]',
                      'absent is only ever the not-found exception'
    end
    %w[System.Security.SecurityException System.UnauthorizedAccessException System.IO.IOException].each do |klass|
      assert_includes script, "catch [#{klass}]"
    end
    assert_includes script, '$_.Exception.GetType().FullName'
    assert_includes script, 'ConvertTo-Json -Compress'
  end

  def test_a_running_or_starting_cluster_service_answers_clustered
    ['Running', 'StartPending'].each do |status|
      fog = allow_standalone(GateFog.new)
      fog.service_out = service_tok(service: service_probe('present', status))
      cr, fog, vm = build_cr(fog: fog)

      cr.destroy_vm(VM_GUID)

      assert_un_clustered_then_deleted(vm, fog)
    end
  end

  def test_a_stopped_service_is_standalone_only_with_the_service_record_present
    # Stopped beside its record is the feature-installed shape: the markers
    # upstream already proved ClusSvc\Parameters and CLUSDB absent.
    fog = allow_standalone(GateFog.new)
    cr, _fog, vm = build_cr(fog: fog)
    cr.destroy_vm(VM_GUID)
    assert_includes vm.calls, [:stop, { turn_off: true }]

    # ...but a stopped service whose own record is not present is a shape the
    # rule names indeterminate.
    fog.service_out = service_tok(service: service_probe('present', 'Stopped'),
                                  svc: leg('absent', ITEM_NOT_FOUND))
    cr2, _fog2, vm2 = build_cr(fog: fog)
    destroy_refused(cr2, 'cluster classification reads did not answer')
    assert_empty vm2.calls
  end

  def test_an_unknown_service_status_is_indeterminate
    ['Paused', 'StopPending', ''].each do |status|
      fog = allow_standalone(GateFog.new)
      fog.service_out = service_tok(service: service_probe('present', status))
      cr, _fog, vm = build_cr(fog: fog)

      destroy_refused(cr, 'cluster classification reads did not answer')
      assert_empty vm.calls
    end
  end

  def test_an_absent_service_is_accepted_only_with_every_store_answered_gone
    absent_leg = leg('absent', ITEM_NOT_FOUND)
    gone = service_probe('absent', nil, nil, 'Microsoft.PowerShell.Commands.ServiceCommandException')
    fog = allow_standalone(GateFog.new)

    # Feature not installed: the service, its record, and the cluster
    # directory all answer the not-found exception (and both markers absent,
    # which allow_standalone already answers).
    fog.service_out = service_tok(service: gone, svc: absent_leg, cdir: absent_leg)
    cr, _fog, vm = build_cr(fog: fog)
    cr.destroy_vm(VM_GUID)
    assert_includes vm.calls, [:stop, { turn_off: true }]

    # ...but the acceptance dies on any other svc or cdir answer: an absent
    # service beside a surviving store says nothing.
    [
      service_tok(service: gone, svc: absent_leg, cdir: leg('present')),
      service_tok(service: gone, svc: absent_leg, cdir: leg('denied', 'System.Security.SecurityException')),
      service_tok(service: gone, svc: leg('present'), cdir: absent_leg),
      service_tok(service: gone, svc: leg('unreadable', 'Other.Exception'), cdir: absent_leg)
    ].each_with_index do |out, index|
      fog.service_out = out
      cr2, _fog2, vm2 = build_cr(fog: fog)
      destroy_refused(cr2, 'cluster classification reads did not answer')
      assert_empty vm2.calls, "branch #{index}"
    end
  end

  def test_a_denied_or_unreadable_service_probe_is_indeterminate
    %w[denied unreadable].each do |result|
      fog = allow_standalone(GateFog.new)
      fog.service_out = service_tok(service: service_probe(result, nil, nil, 'System.Security.SecurityException'),
                                    svc: leg('absent', ITEM_NOT_FOUND),
                                    cdir: leg('absent', ITEM_NOT_FOUND))
      cr, _fog, vm = build_cr(fog: fog)

      destroy_refused(cr, 'cluster classification reads did not answer')
      assert_empty vm.calls
    end
  end

  def test_short_of_a_well_formed_service_token_is_always_indeterminate
    [
      ShellOut.new('', '', 0),                                    # fog's nil-on-empty-stdout shape
      ShellOut.new('Get-Service : boom', '', 0),                  # not JSON
      ShellOut.new('{"result":"absent"}', '', 0),                 # the marker shape, not this one
      ShellOut.new('{"service":{"result":"present","status":"Stopped"},"svc":null,"cdir":null}', '', 0),
      RuntimeError.new('the WinRM receive died')                  # fog raising at all
    ].each_with_index do |out, index|
      fog = allow_standalone(GateFog.new)
      fog.service_out = out
      cr, _fog, vm = build_cr(fog: fog)

      destroy_refused(cr, 'cluster classification reads did not answer')
      assert_empty vm.calls, "branch #{index}"
    end
  end

  # --- N6: the self rung at destroy time -------------------------------------------------

  def test_a_machine_on_another_node_is_refused_by_the_self_rung
    fog = allow_standalone(GateFog.new)
    vm = VmDouble.new
    vm.computer_name = 'hv-node2.lab.maughmer.net'
    cr, _fog, vm = build_cr(fog: fog, vm: vm)

    destroy_refused(cr, 'other than this compute resource')
    assert_empty vm.calls, 'the self rung lands before anything is stopped or deleted'
  end

  def test_a_machine_without_a_computer_name_is_refused
    fog = allow_standalone(GateFog.new)
    vm = VmDouble.new
    vm.computer_name = nil
    cr, _fog, vm = build_cr(fog: fog, vm: vm)

    destroy_refused(cr, 'other than this compute resource')
    assert_empty vm.calls
  end

  def test_an_endpoint_that_cannot_name_itself_refuses_the_destroy
    fog = allow_standalone(GateFog.new)
    cr, _fog, vm = build_cr(fog: fog)
    cr.stubs(:hypervisor).raises(Fog::Hyperv::Errors::PSError.new(ShellOut.new('', 'gone', 1), 'Get-VMHost'))

    destroy_refused(cr, 'other than this compute resource')
    assert_empty vm.calls
  end

  # --- through the opened gate --------------------------------------------------------------

  def test_an_allowed_destroy_detaches_and_removes_the_vm_only
    fog = allow_standalone(GateFog.new)
    cr, fog, vm = build_cr(fog: fog)

    cr.destroy_vm(VM_GUID)

    assert_equal [VM_GUID], fog.servers_default.get_calls
    assert_includes vm.calls, [:stop, { turn_off: true }]
    assert_includes vm.calls, [:destroy, false]
    assert_not_includes vm.calls, [:destroy, true], 'the config folder is PLG-22’s to delete'
    vm.hard_drives.each do |hdd|
      assert_includes hdd.calls, [:destroy, false], 'the destroy detaches; it does not delete the VHDX'
      assert_not_includes hdd.calls, [:destroy, true]
    end
    assert_equal 3, fog.marker_cmd_calls.size, 'both markers and the service-state read were asked'
    assert_equal 1, fog.chain_reads.size, 'and the destroy pre-flight asked the chain question once'
    assert_empty fog.fog_calls_named(:remove_item, :remove_vm)
  end

  def test_a_machine_fog_cannot_find_is_the_same_nothing_as_not_found
    fog = allow_standalone(GateFog.new)
    cr, _fog, vm = build_cr(fog: fog)
    # After build_cr, because build_cr wires its own machine in: the fog now
    # answers no machine at all for any lookup.
    fog.servers_default = ServersDouble.new(nil)

    assert_equal true, cr.destroy_vm(VM_GUID)
    assert_empty vm.calls, 'nothing was touched: there was nothing to touch'
  end
end
