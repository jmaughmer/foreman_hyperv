# frozen_string_literal: true

require 'test_helper'
require 'active_support/test_case'

# The destroy gate, era-free. A destroy is refused when, and only when, the
# classification reads say INDETERMINATE (a membership read that did not answer
# or a combined pre-flight that did not answer is not a license to delete) or
# the machine lives on another node (the self rung — per-node addressing
# belongs to the routed create, not to a destroy wearing a UUID). A clustered
# answer is no longer a refusal: the machine is un-clustered first — its role
# released — and then deleted, with files and folders kept unless their
# attribution licenses the delete (those live in the folder/drive suites).
# The classification is one minimal WQL membership read plus ONE combined
# pre-flight: the ClusSvc service probe, its service record, the cluster
# directory, the two configured markers (opened and read through named
# cmdlets — Get-ItemProperty, Get-Content, Get-Item), and, when a machine is
# named, the checkpoint chain verdict, all riding a single JSON reply. The
# script is WDAC/CLM-safe — built-in cmdlets only, no Add-Type and no
# P/Invoke — so app-control hosts answer like every other host; a running or
# starting ClusSvc answers clustered, a present marker answers clustered, and
# every denied, unreadable, or unknown shape is indeterminate. These need a
# booted Foreman (compute resources are Active Record), so the file looks for
# the app around the plugin and says so out loud where none exists.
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

  VM_NAME = 'destroy-vm'
  VM_GUID = '94f8b7b0-2a1d-4a1d-9f2e-6c0f1d2e3a4b'
  HOST = 'node-a.example.com'

  ShellOut = Struct.new(:stdout, :stderr, :exitcode)

  ITEM_NOT_FOUND = 'System.Management.Automation.ItemNotFoundException'

  # Captures log lines so a test can pin WHAT a line says, not just that the
  # step logged at all.
  class LogCapture
    attr_reader :lines

    def initialize
      @lines = []
    end

    %i[debug info warn error fatal].each do |level|
      define_method(level) { |message, *_rest| @lines << message.to_s }
    end
  end

  # The gate's two fog commands: the membership WQL, and the ONE combined
  # pre-flight whose JSON reply carries the service probe, the service
  # record, the cluster directory, the two markers, and (when a machine is
  # named) the checkpoint verdict. Tests script the individual legs and the
  # fake assembles the one reply; `preflight_out` replaces the whole reply
  # for the malformed-shape tests. Routing on 'Get-Service' keeps the
  # combined pre-flight and the live checkpoint fallback honest about which
  # command asked.
  class GateFog
    attr_accessor :wql_rows, :wql_error, :servers_default, :preflight_out,
                  :snapshot_out, :checkpoints_answer, :omit_checkpoints_leg,
                  :null_checkpoints_leg,
                  :service_leg, :svc_leg, :cdir_leg, :params_leg, :clusdb_leg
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
              preflight_out.nil? ? combined_token : preflight_out
            elsif script.include?('Get-VMSnapshot')
              # The live checkpoint fallback, asked only when the pre-flight
              # carried no chain leg; the default answer is a machine with no
              # checkpoints, which is what every other test drives past.
              @snapshot_out.nil? ? ShellOut.new('ABSENT', '', 0) : @snapshot_out
            end
      raise out if out.is_a?(Exception)

      out
    end

    # The one reply's JSON, assembled from the scripted legs. The chain leg
    # rides unless a test omits it (the live-fallback shape); its default is
    # the answer of a machine with no checkpoints.
    def combined_token
      token = { 'service' => service_leg, 'svc' => svc_leg, 'cdir' => cdir_leg,
                'params' => params_leg, 'clusdb' => clusdb_leg }
      if null_checkpoints_leg
        # The fixed bag pre-declares the leg: a no-probe pre-flight answers
        # JSON null, which must ride the same road as an absent key.
        token['checkpoints'] = nil
      else
        token['checkpoints'] = checkpoints_answer.nil? ? 'ABSENT' : checkpoints_answer unless omit_checkpoints_leg
      end
      ShellOut.new(Fog::JSON.encode(token), '', 0)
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

    def fog_calls_named(*names)
      fog_calls.select { |(name, _args)| names.include?(name) }
    end

    # The one combined pre-flight per destroy: markers, stores, service
    # state, and the chain verdict in a single round trip.
    def pre_flight_calls
      cmd_calls.select { |script| script.include?('Get-Service') }
    end

    # The live checkpoint fallbacks only: the combined pre-flight also names
    # Get-VMSnapshot for its own chain leg, so the two must stay separable.
    def checkpoint_cmd_calls
      cmd_calls.select { |script| script.include?('Get-VMSnapshot') && script.exclude?('Get-Service') }
    end
  end

  # fog's servers collection, including the get the destroy path starts from.
  class ServersDouble
    attr_reader :get_calls

    def initialize(vm)
      @vm = vm
      @get_calls = []
    end

    def all(*_args)
      [@vm].compact
    end

    def get(id, *_args)
      @get_calls << id
      @vm
    end
  end

  class HddDouble
    attr_reader :calls
    attr_accessor :path, :support_persistent_reservations

    def initialize(name = 'disk')
      @calls = []
      @path = "C:\\VMs\\#{VM_NAME}\\#{name}.vhdx"
      # The sharing state is a read: nil (unread) keeps the file, and only a
      # proven false licenses the delete.
      @support_persistent_reservations = nil
    end

    def destroy(underlying: false)
      @calls << [:destroy, underlying]
    end
  end

  # The machine fog's servers.get hands back, with every lifecycle step and
  # every destroy-side argument recorded — including the underlying flags the
  # gate weighs and the role flag the belt reads. It carries no service, as
  # fog's reads of this machine had none: everything the destroy asks over the
  # wire rides the resource's own fog below.
  class VmDouble
    attr_accessor :id, :name, :computer_name, :path, :clustered, :is_clustered, :state,
                  :raise_unsafe_deletion
    attr_reader :calls

    def initialize
      @id = VM_GUID
      @name = VM_NAME
      @computer_name = HOST
      @path = "C:\\VMs\\#{VM_NAME}"
      @state = :Running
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

    # fog's Server reads the owner through the machine's cluster role and
    # falls back to the computer name; these doubles carry no role, so the
    # answer is the fallback the real Server gives on a role-less machine.
    def owner_node
      computer_name
    end

    def service
      nil
    end

    def clustered?
      @clustered
    end

    # Fog::Hyperv::Compute::Server#teardown is destroy's entry point: the fused
    # script releases the role (when the cluster answered one), stops, deletes
    # the named VHD paths and removes the config folder when licensed.
    # The double answers in the vocabulary these assertions pin: the machine
    # records the whole ask, each drive records whether its file was named
    # for deletion. The fog-side guard raises BEFORE any deletion, so an
    # UnsafeDeletion attempt touches no drive.
    def teardown(delete_vhd_paths: [], underlying: false, remove_cluster_role: false)
      @calls << [:teardown, { delete_vhd_paths: delete_vhd_paths, underlying: underlying,
                              remove_cluster_role: remove_cluster_role }]
      raise Fog::Hyperv::Errors::UnsafeDeletion, 'the folder holds a file this delete did not name' if
        underlying && @raise_unsafe_deletion

      @hard_drives.each { |hdd| hdd.calls << [:destroy, delete_vhd_paths.include?(hdd.path)] }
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
    cr = ForemanHyperv::Hyperv.new(name: 'test-cr', url: url, user: 'u', password: 'p')
    cr.stubs(:client).returns(fog)
    cr.stubs(:hypervisor).returns(stub('hypervisor', name: host_name,
                                                     virtual_machine_path: nil,
                                                     virtual_hard_disk_path: nil))
    [cr, fog, vm]
  end

  # One leg of the combined pre-flight token, in the shape fog's
  # ConvertTo-Json produces.
  def leg(result, type = nil)
    { 'result' => result, 'type' => type }
  end

  # The Get-Service probe leg: the answer's result, its status exactly as
  # the script's token strings them, and the exception class when the read
  # did not answer.
  def service_probe(result, status = nil, type = nil)
    { 'result' => result, 'status' => status, 'type' => type }
  end

  # The answers of a clean stand-alone host, shape for shape: the
  # 1359 fault and, in one combined pre-flight, both markers answered
  # not-found and the ClusSvc service stopped beside its service record —
  # the feature-installed shape the dual markers have already cleared.
  def allow_standalone(fog)
    fog.wql_error = WinRM::WinRMWSManFault.new(
      'WSMan Fault: [WSMAN ERROR CODE: 1359]', ForemanHyperv::Hyperv::WIRE_CODE_CLUSTER_UNAVAILABLE
    )
    fog.params_leg = leg('absent', ITEM_NOT_FOUND)
    fog.clusdb_leg = leg('absent', ITEM_NOT_FOUND)
    fog.svc_leg = leg('present')
    fog.cdir_leg = leg('absent', ITEM_NOT_FOUND)
    fog.service_leg = service_probe('present', 'Stopped')
    fog
  end

  # What a clustered answer costs now: the role released through the removal
  # transport, the machine stopped, drives detached without touching files (no
  # storage root was named to attribute them to), and the folder kept for the
  # same reason: nothing the endpoint reported attributes it to this machine.
  # The teardown's whole ask, as the plugin sent it: the one fused shell.
  def teardown_kwargs(vm)
    call = vm.calls.find { |entry| entry.is_a?(Array) && entry.first == :teardown }
    call&.last
  end

  def assert_un_clustered_then_deleted(vm, fog)
    teardown = teardown_kwargs(vm)
    assert teardown, 'the machine is torn down'
    assert_equal true, teardown[:remove_cluster_role],
                 'the machine’s own role rides the fused teardown — the one script releases it first'
    assert_empty fog.fog_calls_named(:remove_cluster_virtual_machine_role),
                 'the role is no separate fog call: the script releases it inside the teardown'
    vm.hard_drives_under_test.each do |hdd|
      assert_includes hdd.calls, [:destroy, false], 'no file rides a delete the endpoint could not attribute'
    end
    assert_equal false, teardown[:underlying], 'the folder stays: no storage root attributed it'
  end

  def destroy_refused(cr, message_fragment)
    error = assert_raises(ForemanHyperv::OperationRefused) { cr.destroy_vm(VM_GUID) }
    assert_includes error.message, message_fragment
    error
  end

  # --- the gate's reading order ----------------------------------------------------

  # The chain question rides the combined pre-flight while the machine is
  # intact. The fog-side chain guard refuses the same delete at wire time, but
  # half a teardown in — these pin that this destroy never starts one.
  def test_a_machine_with_checkpoints_is_refused_before_anything_moves
    fog = allow_standalone(GateFog.new)
    cr, _fog, vm = build_cr(fog: fog)
    fog.checkpoints_answer = 'PRESENT:2'

    error = assert_raises(ForemanHyperv::OperationRefused) { cr.destroy_vm(VM_GUID) }

    assert_includes error.message, 'checkpoints'
    assert_equal [], vm.calls, 'the refusal stops the destroy before stop, detach, or delete'
  end

  def test_an_unanswered_checkpoint_read_refuses_the_destroy_too
    fog = allow_standalone(GateFog.new)
    cr, _fog, vm = build_cr(fog: fog)
    fog.checkpoints_answer = 'UNKNOWN'

    error = assert_raises(ForemanHyperv::OperationRefused) { cr.destroy_vm(VM_GUID) }

    assert_includes error.message, 'checkpoint read did not answer',
                    'a chain that cannot be seen cannot be proven absent'
    assert_equal [], vm.calls
  end

  # A pre-flight that carried no chain leg leaves the chain question to the
  # live fallback, asked once through the machine's node-scoped service where
  # it has one — and a fallback that dies mid-read is still :unknown.
  # Saved holds its state in a file: the fused script's discard branch
  # (Remove-VMSavedState) is the Saved answer — the plugin owes no stop verb
  # at all, live states included.
  def test_a_saved_machine_rides_the_teardown_discard_not_a_plugin_stop
    fog = allow_standalone(GateFog.new)
    cr, _fog, vm = build_cr(fog: fog)
    vm.state = :Saved

    cr.destroy_vm(VM_GUID)

    assert teardown_kwargs(vm),
           'the teardown rides — the script’s discard branch is the Saved answer'
    refute vm.calls.any? { |call| call.is_a?(Array) && call.first == :stop },
           'the plugin owes no stop verb: the discard decision is the script’s'
  end

  def test_a_running_machine_still_stops_hard_inside_the_teardown
    fog = allow_standalone(GateFog.new)
    cr, _fog, vm = build_cr(fog: fog)

    cr.destroy_vm(VM_GUID)

    assert teardown_kwargs(vm), 'the teardown rides — the script’s stop branch is the hard stop'
    refute vm.calls.any? { |call| call.is_a?(Array) && call.first == :stop },
           'the plugin owes no separate stop: the fused script is the one shell'
  end

  def test_a_pre_flight_without_the_chain_leg_asks_the_chain_live
    fog = allow_standalone(GateFog.new)
    fog.omit_checkpoints_leg = true
    fog.snapshot_out = SocketError.new('winrm went away')
    cr, _fog, vm = build_cr(fog: fog)

    destroy_refused(cr, 'checkpoint read did not answer')
    assert_equal 1, fog.pre_flight_calls.size
    assert_equal 1, fog.checkpoint_cmd_calls.size, 'the fallback asks the chain once'
    assert_equal [], vm.calls
  end

  # The pre-declared bag answers a never-emitted chain leg with JSON null.
  # Null is not an answer about the chain: the question rides the live
  # fallback, exactly as for an absent key — never a refusal of its own.
  def test_a_null_chain_leg_is_no_answer_and_the_chain_question_rides_the_live_fallback
    fog = allow_standalone(GateFog.new)
    fog.null_checkpoints_leg = true
    fog.snapshot_out = ShellOut.new('ABSENT', '', 0)
    cr, _fog, _vm = build_cr(fog: fog)

    cr.destroy_vm(VM_GUID)

    assert_equal 1, fog.pre_flight_calls.size
    assert_equal 1, fog.checkpoint_cmd_calls.size, 'null is no leg: the live probe answers the chain once'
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
    assert_empty fog.pre_flight_calls
    assert_un_clustered_then_deleted(vm, fog)
  end

  def test_a_clustered_membership_reading_answers_clustered
    fog = allow_standalone(GateFog.new)
    fog.wql_error = nil
    fog.wql_rows = { name: 'hv-cluster' }
    cr, fog, vm = build_cr(fog: fog)

    cr.destroy_vm(VM_GUID)

    assert_empty fog.pre_flight_calls, 'a clustered reading decides before the pre-flight is asked'
    assert_un_clustered_then_deleted(vm, fog)
  end

  def test_an_unreadable_membership_read_refuses_before_the_pre_flight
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
  # together read not-clustered exactly like the 1359 shape.
  def test_a_membership_namespace_refusal_with_its_sentence_reads_not_clustered
    fog = allow_standalone(GateFog.new)
    fog.wql_error = WinRM::WinRMWMIError.new(
      '<p:Message>The WS-Management service cannot process the request. ' \
      'The CIM namespace root/mscluster is invalid. </p:Message>',
      ForemanHyperv::Hyperv::WIRE_CODE_NAMESPACE_REFUSED
    )
    cr, _fog, vm = build_cr(fog: fog)

    cr.destroy_vm(VM_GUID)

    assert teardown_kwargs(vm), 'the proven stand-alone answer lets the destroy run'
    refute vm.calls.any? { |call| call.is_a?(Array) && call.first == :stop },
           'the fused script is the one shell: no separate stop'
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

  # --- the configured markers, inside the combined pre-flight ------------------------

  def test_a_present_marker_answers_as_a_cluster_compute_resource
    fog = allow_standalone(GateFog.new)
    fog.clusdb_leg = leg('present')
    cr, _fog, vm = build_cr(fog: fog)

    # Concordant markers are exactly the maintenance shape: the membership
    # read can answer 1359 while CLUSDB and the ClusSvc parameters key stay
    # present. A cluster compute resource, and the destroy takes the
    # clustered path.
    cr.destroy_vm(VM_GUID)

    assert_un_clustered_then_deleted(vm, fog)
  end

  def test_a_denied_or_unreadable_marker_refuses_as_an_unknown
    %w[denied unreadable].each do |result|
      fog = allow_standalone(GateFog.new)
      fog.params_leg = leg(result, 'System.Security.SecurityException')
      cr, _fog, vm = build_cr(fog: fog)

      destroy_refused(cr, 'cluster classification reads did not answer')
      assert_empty vm.calls
    end
  end

  # --- the service legs of the combined pre-flight -----------------------------------

  def test_the_service_script_names_its_primitives_and_carries_the_classes
    cr, _fog, _vm = build_cr

    script = cr.send(:cluster_service_read_script)

    assert_includes script, 'Get-Service -Name ClusSvc -ErrorAction Stop'
    assert_not_includes script, 'Add-Type', 'no compiled code: app-control hosts must answer like every host'
    assert_not_includes script, 'clusapi.dll', 'the P/Invoke is gone: WDAC and CLM hosts block Add-Type'
    assert_includes script, 'Status.ToString()'
    assert_includes script, "Get-ItemProperty -LiteralPath 'HKLM:\\SYSTEM\\CurrentControlSet\\Services\\ClusSvc'"
    assert_includes script, "Get-Item -LiteralPath 'C:\\Windows\\Cluster'"
    assert_includes script, "Get-Content -LiteralPath 'C:\\Windows\\Cluster\\CLUSDB' -TotalCount 1",
                    'the file marker is OPENED AND READ: Get-Item never opens an ACL-denied file'
    assert_includes script,
                    "Get-ItemProperty -LiteralPath 'HKLM:\\SYSTEM\\CurrentControlSet\\Services\\ClusSvc\\Parameters'"
    assert_not_includes script, 'Test-Path', 'every store is opened through the named primitive'
    assert_includes script, 'catch [Microsoft.PowerShell.Commands.ServiceCommandException]',
                    'absent is only ever the not-found exception the cmdlet raises'
    assert_includes script, 'catch [System.Management.Automation.ItemNotFoundException]',
                    'absent is only ever the not-found exception'
    assert_includes script, 'clusdb = $null; checkpoints = $null }',
                    'the bag pre-declares every leg property: assigning a property absent from a ' \
                    'fixed pscustomobject is a runtime failure that parses clean, passes every fake, ' \
                    'and speaks only on a real host'
    %w[System.Security.SecurityException System.UnauthorizedAccessException System.IO.IOException].each do |klass|
      assert_includes script, "catch [#{klass}]"
    end
    assert_includes script, '$_.Exception.GetType().FullName'
    assert_includes script, 'ConvertTo-Json -Compress'
  end

  def test_a_running_or_starting_cluster_service_answers_clustered
    %w[Running StartPending].each do |status|
      fog = allow_standalone(GateFog.new)
      fog.service_leg = service_probe('present', status)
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
    assert teardown_kwargs(vm), 'the proven standalone answer tears the machine down'

    # ...but a stopped service whose own record is not present is a shape the
    # rule names indeterminate.
    fog.svc_leg = leg('absent', ITEM_NOT_FOUND)
    cr2, _fog2, vm2 = build_cr(fog: fog)
    destroy_refused(cr2, 'cluster classification reads did not answer')
    assert_empty vm2.calls
  end

  def test_an_unknown_service_status_is_indeterminate
    ['Paused', 'StopPending', ''].each do |status|
      fog = allow_standalone(GateFog.new)
      fog.service_leg = service_probe('present', status)
      cr, _fog, vm = build_cr(fog: fog)

      destroy_refused(cr, 'cluster classification reads did not answer')
      assert_empty vm.calls
    end
  end

  def test_an_absent_service_is_accepted_only_with_every_store_answered_gone
    absent_leg = leg('absent', ITEM_NOT_FOUND)
    gone = service_probe('absent', nil, 'Microsoft.PowerShell.Commands.ServiceCommandException')
    fog = allow_standalone(GateFog.new)

    # Feature not installed: the service, its record, and the cluster
    # directory all answer the not-found exception (and both markers absent,
    # which allow_standalone already answers).
    fog.service_leg = gone
    fog.svc_leg = absent_leg
    fog.cdir_leg = absent_leg
    cr, _fog, vm = build_cr(fog: fog)
    cr.destroy_vm(VM_GUID)
    assert teardown_kwargs(vm), 'the accepted absent-service shape tears the machine down'

    # ...but the acceptance dies on any other svc or cdir answer: an absent
    # service beside a surviving store says nothing.
    [
      { svc: absent_leg, cdir: leg('present') },
      { svc: absent_leg, cdir: leg('denied', 'System.Security.SecurityException') },
      { svc: leg('present'), cdir: absent_leg },
      { svc: leg('unreadable', 'Other.Exception'), cdir: absent_leg }
    ].each_with_index do |shape, index|
      fog.svc_leg = shape[:svc]
      fog.cdir_leg = shape[:cdir]
      cr2, _fog2, vm2 = build_cr(fog: fog)
      destroy_refused(cr2, 'cluster classification reads did not answer')
      assert_empty vm2.calls, "branch #{index}"
    end
  end

  def test_a_denied_or_unreadable_service_probe_is_indeterminate
    %w[denied unreadable].each do |result|
      fog = allow_standalone(GateFog.new)
      fog.service_leg = service_probe(result, nil, 'System.Security.SecurityException')
      fog.svc_leg = leg('absent', ITEM_NOT_FOUND)
      fog.cdir_leg = leg('absent', ITEM_NOT_FOUND)
      cr, _fog, vm = build_cr(fog: fog)

      destroy_refused(cr, 'cluster classification reads did not answer')
      assert_empty vm.calls
    end
  end

  def test_short_of_a_well_formed_pre_flight_reply_is_always_indeterminate
    [
      ShellOut.new('', '', 0),                                    # fog's nil-on-empty-stdout shape
      ShellOut.new('Get-Service : boom', '', 0),                  # not JSON
      ShellOut.new('{"result":"absent"}', '', 0),                 # one bare leg, not the token
      ShellOut.new('{"service":{"result":"present","status":"Stopped"},"svc":null,"cdir":null,' \
                   '"params":null,"clusdb":null}', '', 0),        # a missing leg is a non-answer
      RuntimeError.new('the WinRM receive died')                  # fog raising at all
    ].each_with_index do |out, index|
      fog = allow_standalone(GateFog.new)
      fog.preflight_out = out
      cr, _fog, vm = build_cr(fog: fog)

      destroy_refused(cr, 'cluster classification reads did not answer')
      assert_empty vm.calls, "branch #{index}"
    end
  end

  # --- the self rung at destroy time -------------------------------------------------

  def test_a_machine_on_another_node_is_refused_by_the_self_rung
    fog = allow_standalone(GateFog.new)
    vm = VmDouble.new
    vm.computer_name = 'node2.lab.example.net'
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

  # --- through the opened gate --------------------------------------------------------

  def test_an_allowed_destroy_detaches_and_removes_the_vm_only
    fog = allow_standalone(GateFog.new)
    cr, fog, vm = build_cr(fog: fog)

    cr.destroy_vm(VM_GUID)

    assert_equal [VM_GUID], fog.servers_default.get_calls
    teardown = teardown_kwargs(vm)
    assert_equal false, teardown[:underlying], 'no storage root attributed the folder, so it stays'
    assert_equal false, teardown[:remove_cluster_role], 'the endpoint answered no role for this machine'
    vm.hard_drives.each do |hdd|
      assert_includes hdd.calls, [:destroy, false], 'no file rides a delete the endpoint could not attribute'
      assert_not_includes hdd.calls, [:destroy, true]
    end
    assert_equal 1, fog.pre_flight_calls.size,
                 'markers, stores, service state, and the chain verdict rode ONE round trip'
    assert_equal 0, fog.checkpoint_cmd_calls.size, 'the chain was answered by the pre-flight: never asked twice'
    assert_empty fog.fog_calls_named(:remove_item, :remove_vm)
  end

  # The fog-side attribution read is the wire-time keeper: when it refuses the
  # folder delete mid-teardown, the destroy must catch it, log the keeper with
  # fog's reason, and retry the teardown keeping every file — never leave a
  # half-torn-down machine.
  def test_an_unsafe_deletion_at_the_wire_keeps_the_folder_and_retries_keeping_it
    fog = allow_standalone(GateFog.new)
    cr, _fog, vm = build_cr(fog: fog)
    cr.stubs(:storage_roots).returns(['C:\VMs'])
    vm.hard_drives_under_test.each { |hdd| hdd.support_persistent_reservations = false }
    vm.raise_unsafe_deletion = true
    log = LogCapture.new
    cr.stubs(:logger).returns(log)

    assert_equal true, cr.destroy_vm(VM_GUID)

    vm_destroys = vm.calls.select { |call| call.is_a?(Array) && call.first == :teardown }
    assert_equal [true, false], vm_destroys.map { |call| call.last[:underlying] },
                 'the folder delete refused at the wire: retried keeping the folder'
    vm.hard_drives_under_test.each do |hdd|
      assert_includes hdd.calls, [:destroy, true], 'the attributed disks were proven deletable'
    end
    assert(log.lines.any? { |line| line.include?('Keeping config folder') },
           "the wire-time keeper is logged with fog's reason, got: #{log.lines.inspect}")
  end

  def test_a_machine_fog_cannot_find_is_the_same_nothing_as_not_found
    fog = allow_standalone(GateFog.new)
    fog.define_singleton_method(:supports_clusters?) { false }
    cr, _fog, vm = build_cr(fog: fog)
    # After build_cr, because build_cr wires its own machine in: the fog now
    # answers no machine at all for any lookup.
    fog.servers_default = ServersDouble.new(nil)

    assert_equal true, cr.destroy_vm(VM_GUID)
    assert_empty vm.calls, 'nothing was touched: there was nothing to touch'
  end

  # ---- ride tickets die with their machine ----------------------------------

  # A ride claim standing over a destroyed machine holds its staged bytes and
  # pre-answers steps of the NEXT build for the whole TTL. Both destroy
  # successes retire it; a refused destroy must leave a live build untouched.

  RIDE_TICKET_KEY = "foreman_hyperv/bootdisk_pull/#{VM_GUID}".freeze
  RIDE_POWER_KEY = "foreman_hyperv/bootdisk_power/#{VM_GUID}".freeze
  RIDE_TASK_KEY = "foreman_hyperv/bootdisk_task/#{VM_GUID}".freeze

  def mint_live_ride
    Rails.cache.write(RIDE_TICKET_KEY, { vm_id: VM_GUID, nonce: 'nonce-destroy', bytes: 10 },
                      expires_in: 60)
    Rails.cache.write(RIDE_POWER_KEY, true, expires_in: 60)
    Rails.cache.write(RIDE_TASK_KEY, 'ep-live', expires_in: 60)
    ForemanTasks::Task.stubs(:find_by).with(id: 'ep-live').returns(stub(state: 'running'))
  end

  def sweep_ride_keys
    [RIDE_TICKET_KEY, RIDE_POWER_KEY, RIDE_TASK_KEY].each { |key| Rails.cache.delete(key) }
  end

  def test_a_destroy_with_a_live_ride_reads_the_real_machine_and_retires_the_ride_afterwards
    fog = allow_standalone(GateFog.new)
    cr, _fog, vm = build_cr(fog: fog)
    mint_live_ride
    ForemanHyperv::BootdiskTransfer.expects(:discard).with('nonce-destroy')

    assert_equal true, cr.destroy_vm(VM_GUID)

    assert_equal false, teardown_kwargs(vm)[:underlying],
                 'the writers finder reads the real machine: the ride stand-in never fronts a destroy'
    assert_nil Rails.cache.read(RIDE_TICKET_KEY)
    assert_nil Rails.cache.read(RIDE_POWER_KEY)
    assert_nil Rails.cache.read(RIDE_TASK_KEY), 'claim, mark and task id leave together'
  ensure
    sweep_ride_keys
  end

  def test_a_destroy_of_a_machine_that_was_already_gone_still_retires_the_live_ride
    fog = allow_standalone(GateFog.new)
    fog.define_singleton_method(:supports_clusters?) { false }
    cr, _fog, _vm = build_cr(fog: fog)
    fog.servers_default = ServersDouble.new(nil)
    mint_live_ride
    ForemanHyperv::BootdiskTransfer.expects(:discard).with('nonce-destroy')

    assert_equal true, cr.destroy_vm(VM_GUID)

    assert_nil Rails.cache.read(RIDE_TICKET_KEY)
    assert_nil Rails.cache.read(RIDE_POWER_KEY)
    assert_nil Rails.cache.read(RIDE_TASK_KEY),
               'the NotFound branch retires the ride too: a machine fog cannot find is gone'
  ensure
    sweep_ride_keys
  end

  def test_a_refused_destroy_leaves_a_live_ride_exactly_as_it_found_it
    fog = allow_standalone(GateFog.new)
    fog.checkpoints_answer = 'PRESENT:2'
    cr, _fog, _vm = build_cr(fog: fog)
    mint_live_ride
    ForemanHyperv::BootdiskTransfer.expects(:discard).never

    destroy_refused(cr, 'checkpoints')

    refute_nil Rails.cache.read(RIDE_TICKET_KEY),
               'a destroy that refused has not earned the right to retire a live build'
    refute_nil Rails.cache.read(RIDE_POWER_KEY)
    refute_nil Rails.cache.read(RIDE_TASK_KEY)
  ensure
    sweep_ride_keys
  end
end
