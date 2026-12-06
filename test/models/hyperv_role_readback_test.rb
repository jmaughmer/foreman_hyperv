# frozen_string_literal: true

require 'test_helper'
require 'active_support/test_case'

# the fog role write is indeterminate once it has been sent — even a
# successful Add answers with Fog::JSON::DecodeError at the pinned fog — so the
# plugin proves success by reading the role back, keyed on the machine's id, as
# a cluster read on the compute resource's own endpoint. Anything short of
# finding the role raises StrandIndeterminate, whose contract is that NOTHING
# is torn down: no stop, no disk deletes, no destroy, no role removal. These
# tests need a booted Foreman (compute resources are Active Record), so the
# file looks for the app around the plugin and says so out loud where none
# exists, rather than pretending the tests ran.
ENV['RAILS_ENV'] = 'test'
# The refusals file defines the same constant when the suites run in one
# process; only the first of them gets to.
unless defined?(FOREMAN_BOOT)
  FOREMAN_BOOT = [
    File.expand_path('../../config/environment.rb', __dir__),
    File.expand_path('../../../config/environment.rb', __dir__),
    File.expand_path('../../../../config/environment.rb', __dir__)
  ].find { |path| File.exist?(path) }
end
require FOREMAN_BOOT if FOREMAN_BOOT && !(defined?(Rails) && Rails.application)

require 'fog/hyperv' if FOREMAN_BOOT || (defined?(Rails) && Rails.application)

# ActiveSupport::TestCase (not bare Minitest) because these cover model-level
# semantics with Active Record compute resources. Rails/RefuteMethods in this
# repo's RuboCop prefers the assert_not_* family over refute_*: assert_not_includes
# ships with ActiveSupport itself, and bare assert_not ships with Foreman's test
# helper, so it is aliased here for the same reason the sister suite aliases it.
class HypervRoleReadbackTest < ActiveSupport::TestCase
  alias assert_not refute

  STRAND_GUID = '94f8b7b0-2a1d-4a1d-9f2e-6c0f1d2e3a4b'
  VM_NAME = 'readback-vm'

  # Records the fog client's calls. The Add and the role readback get scripted
  # behaviors; every other fog call lands in fog_calls, so a teardown call that
  # must not happen on an indeterminate create is visible as a failure.
  class FogDouble
    attr_accessor :add_behavior, :role_values, :role_error, :servers_default
    attr_reader :add_calls, :role_calls, :fog_calls

    def initialize
      @add_calls = []
      @role_calls = []
      @role_values = []
      @fog_calls = []
    end

    # The Add rides a real singleton method, so the plugin's send finds it
    # the way it finds any fog method; respond_to_missing? keeps the double
    # honest for the fog calls it does not define.
    def define_add
      fog = self
      singleton_class.define_method(:add_cluster_virtual_machine_role) do |**kwargs|
        fog.add_calls << kwargs
        fog.add_behavior&.call
        true
      end
    end

    def method_missing(name, *args)
      case name
      when :servers
        servers_default
      when :cluster_virtual_machine_roles
        self
      when :all
        role_calls << args.first
        raise role_error if role_error

        role_values.is_a?(Proc) ? role_values.call : role_values
      else
        fog_calls << [name, args]
        nil
      end
    end

    def respond_to_missing?(name, include_all = false)
      %i[servers cluster_virtual_machine_roles all].include?(name) || super
    end

    # Any fog call that would take the machine apart. A strand answer must
    # leave this empty; the deterministic rollback is expected to use it.
    def teardown_calls
      fog_calls.select { |(name, _args)| name.to_s.match?(/destroy|remove|delete|stop|shutdown/) }
    end
  end

  # fog's servers collection: create_vm builds the machine through
  # client.servers.new(attributes), which hands back the unsaved Server — the
  # double answers with the VmDouble that records every lifecycle step after.
  # The attributes are recorded so the create can be pinned on what it
  # actually asked fog for.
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

  # The machine fog's servers.new builds: enough of the Server interface for
  # create_vm, with every lifecycle step recorded.
  class VmDouble
    attr_accessor :id, :name, :computer_name, :path, :generation
    # the plugin's fog extension gives every fog server this accessor;
    # a double of that class answers to it too.
    attr_accessor :switch_name_resolver
    attr_reader :calls

    def initialize
      @id = STRAND_GUID
      @name = VM_NAME
      @computer_name = 'node1.example.com'
      @path = "C:\\ClusterVolume\\{#{VM_NAME}}"
      @generation = :BIOS
      @calls = []
      @persisted = false
    end

    def create(*_args)
      @calls << :create
      @persisted = true
    end

    def persisted?
      @persisted
    end

    def start
      @calls << :start
    end

    def stop(**_kwargs)
      @calls << :stop
    end

    # New-VM answers the machine stopped, and this strand's failure lands
    # before the start step: the machine is Off, and the rollback's stop
    # guard reads this.
    def state
      :Off
    end

    def destroy(underlying: false)
      @calls << [:destroy, underlying]
    end

    def hard_drives
      @calls << :hard_drives
      []
    end

    def placement_path=(value)
      @calls << [:placement_path=, value]
    end
  end

  # One fog role row, shaped like Fog's ClusterVirtualMachineRole model.
  RoleDouble = Struct.new(:virtual_machine_id, :name, :owner_node)

  # Captures the log lines the strand record is asserted on.
  class LogRecorder
    attr_reader :warnings, :infos

    def initialize
      @warnings = []
      @infos = []
    end

    def warn(message)
      @warnings << message.to_s
    end

    def info(message)
      @infos << message.to_s
    end

    def error(message); end

    def debug(message); end
  end

  def setup
    unless FOREMAN_BOOT || (defined?(Rails) && Rails.application)
      skip 'Needs a booted Foreman (rake test:plugins): these cover model-level role semantics.'
    end
    begin
      require 'mocha/minitest'
    rescue LoadError
      skip 'mocha is not available outside the Foreman bundle.'
    end
  end

  # A compute resource whose whole fog world is the double, with the create
  # path's non-role steps stubbed out: this file is about the role write and
  # its readback, and the stubs keep these tests on that contract and out of
  # the NIC, volume and placement paths the sibling suites pin.
  def build_cr(fog: FogDouble.new, vm: VmDouble.new, log: LogRecorder.new)
    fog.servers_default = ServersDouble.new(vm)
    fog.define_add

    cr = ForemanHyperv::Hyperv.new(
      name: 'test-cr', url: 'http://node1.example.com:5985/wsman', user: 'u', password: 'p'
    )
    cr.stubs(:client).returns(fog)
    cr.stubs(:hypervisor).returns(
      stub('hypervisor', name: 'node1.example.com', virtual_machine_path: 'C:\\VMs')
    )
    cr.stubs(:cluster_named).returns(stub('cluster'))
    cr.stubs(:placement_storage).returns(nil)
    cr.stubs(:validate_interfaces)
    cr.stubs(:validate_volumes)
    cr.stubs(:create_interfaces)
    cr.stubs(:create_volumes)
    cr.stubs(:logger).returns(log)
    [cr, fog, vm, log]
  end

  # The proof-wait's clock: monotonic in production, scripted here so the
  # suite pins the budget's shape without running it. Every sleep advances
  # the clock by exactly what it asked for, and the sleeps are recorded —
  # the wait's total and its per-step shape are both arithmetic.
  def script_clock(cr)
    now = 1_000.0
    slept = []
    cr.define_singleton_method(:readback_clock) { now }
    cr.define_singleton_method(:sleep) do |seconds|
      slept << seconds
      now += seconds
    end
    slept
  end

  def create_attrs
    {
      name: VM_NAME,
      start: '1',
      generation: 2,
      memory_startup: '1024',
      processor_count: '1',
      dynamic_memory_enabled: '0',
      notes: 'readback tests'
    }
  end

  # --- the indeterminate class: fog raised after the send ---------------------

  # The fog behaviour: the Add SUCCEEDS remotely and raises
  # Fog::JSON::DecodeError on the empty reply. With the readbacks still not
  # finding the role the outcome is indeterminate — and nothing may be touched.
  def test_decode_error_with_empty_readback_leaves_everything_untouched
    fog = FogDouble.new
    fog.add_behavior = -> { raise Fog::JSON::DecodeError, "could not parse reply: %s and 'quoted' \e[31m" }
    cr, fog, vm, log = build_cr(fog: fog)
    script_clock(cr)

    error = assert_raises(ForemanHyperv::StrandIndeterminate) { cr.create_vm(create_attrs) }

    assert_equal 1, fog.add_calls.size, 'the Add must have been attempted once'
    assert_operator fog.role_calls.size, :>, 1,
                    'the proof reads past the first miss before the outcome counts as unknown'
    fog.role_calls.each { |filters| assert_equal STRAND_GUID, filters[:vm_id] }

    assert_includes vm.calls, :create
    assert_not_includes vm.calls, :stop
    assert_not_includes vm.calls, :start
    assert_not vm.calls.any? { |call| call.is_a?(Array) && call.first == :destroy },
               'an indeterminate create must never destroy the machine'
    assert_not vm.calls.include?(:hard_drives), 'must not even enumerate drives to delete them'
    assert_empty fog.teardown_calls, 'no fog teardown call may reach the client on an indeterminate create'

    # The strand record: operator-visible, quoting the failure in safe text.
    strand_lines = log.warnings.grep(/cluster role strand/)
    assert_equal 1, strand_lines.size
    assert_includes strand_lines.first, STRAND_GUID
    assert_includes strand_lines.first, 'Fog::JSON::DecodeError'

    # Rendering must not raise: Foreman::Exception sprintfs its template with
    # these params at render time, so no percent may survive anywhere. Fog's own
    # text is quoted sanitized — percent tokens neutralised, control characters
    # removed, capped — and the words themselves stay readable for the operator,
    # which is what the design promises and what the log and the UI can carry
    # safely (this text is never interpolated into anything that executes).
    message = error.message
    assert_includes message, STRAND_GUID
    assert_includes message, 'Fog::JSON::DecodeError'
    assert_includes message, 'could not parse reply', 'the first line survives, sanitized'
    assert_not_includes message, '%'
    assert_not_includes message, "\e", 'terminal escapes must not reach the log line or the UI'
    assert_includes message, 'could not parse reply: s and',
                    'the percent token inside the quoted first line is neutralised, the text survives'
  end

  # EVERY exception class after the send is indeterminate — transport
  # faults and timeouts with partial stdout included.
  def test_every_post_send_error_class_is_indeterminate
    [
      Fog::JSON::DecodeError.new('could not parse reply'),
      Fog::Hyperv::Errors::ServiceError.new('WSManFault: the WS-Management service cannot complete the operation'),
      Timeout::Error.new('WinRM receive timed out after 70s with partial stdout')
    ].each do |failure|
      fog = FogDouble.new
      fog.add_behavior = -> { raise failure }
      cr, fog, vm, _log = build_cr(fog: fog)
      script_clock(cr)

      strand = assert_raises(ForemanHyperv::StrandIndeterminate, "for #{failure.class}") do
        cr.create_vm(create_attrs)
      end
      assert_includes strand.message, failure.class.name
      assert_not_includes vm.calls, :stop
      assert_not(vm.calls.any? { |call| call.is_a?(Array) && call.first == :destroy })
      assert_empty fog.teardown_calls
      assert_operator fog.role_calls.size, :>, 1
    end
  end

  # A readback that cannot answer is not an absent readback: the attempt is
  # spent and the outcome stays indeterminate. Nothing is touched here either.
  def test_raising_readback_is_indeterminate_and_touches_nothing
    fog = FogDouble.new
    fog.role_error = Fog::Hyperv::Errors::ServiceError.new('Get-ClusterVirtualMachineRole: 0x80070005')
    cr, fog, vm, log = build_cr(fog: fog)
    script_clock(cr)

    strand = assert_raises(ForemanHyperv::StrandIndeterminate) { cr.create_vm(create_attrs) }

    assert_operator fog.role_calls.size, :>, 1, 'a readback that raises still spends the proof-wait'
    assert_not vm.calls.include?(:stop)
    assert_empty fog.teardown_calls
    assert_includes strand.message, 'Fog::Hyperv::Errors::ServiceError'
    assert(log.warnings.any? { |line| line.include?('cluster role strand') })
  end

  # --- the proof: a readback that FINDS the role ------------------------------

  def test_role_found_by_id_proves_success_and_starts_the_machine
    fog = FogDouble.new
    fog.role_values = [RoleDouble.new(STRAND_GUID.upcase, "Virtual Machine #{VM_NAME}", 'node2')]
    cr, fog, vm, log = build_cr(fog: fog)

    result = cr.create_vm(create_attrs)

    assert_same vm, result
    assert_equal 1, fog.servers.new_calls.size,
                 'the create must build its machine through the fog servers collection'
    assert_equal VM_NAME, fog.servers.new_calls.first[:name]
    assert_includes vm.calls, :start, 'a proven role must not strand the create before its start'
    assert_equal 1, fog.role_calls.size, 'the first proof ends the retries'
    assert_not(log.warnings.any? { |line| line.include?('cluster role strand') })
    assert_empty fog.teardown_calls
  end

  # The role's VM-id property is reported but undocumented, so a blank id with
  # the documented role name is the fallback proof.
  def test_role_found_by_name_when_id_property_is_blank_still_proves_success
    fog = FogDouble.new
    fog.role_values = [RoleDouble.new(nil, "virtual machine #{VM_NAME}", 'node1')]
    cr, _fog, vm, _log = build_cr(fog: fog)

    assert_same vm, cr.create_vm(create_attrs)
    assert_includes vm.calls, :start
  end

  # A clean "absent" is also not a proof: the Add may simply not have committed
  # yet. It strands, it does not roll back (B3 pins exactly this shape).
  def test_silently_clean_absent_readback_strands_rather_than_rolls_back
    fog = FogDouble.new
    fog.role_values = []
    cr, fog, vm, log = build_cr(fog: fog)
    script_clock(cr)

    strand = assert_raises(ForemanHyperv::StrandIndeterminate) { cr.create_vm(create_attrs) }

    assert_operator fog.role_calls.size, :>, 1, 'a clean absent read still spends the proof-wait'
    assert_not vm.calls.include?(:stop)
    assert_empty fog.teardown_calls
    assert_includes strand.message, 'readback-empty'
    assert_not_includes strand.message, '%'
    assert(log.warnings.any? { |line| line.include?('readback-empty') })
  end

  # Somebody else's roles in the answer are an absent answer for us.
  def test_unrelated_roles_do_not_prove_anything
    fog = FogDouble.new
    fog.role_values = [
      RoleDouble.new('11b62f52-3c60-4b8e-a5d1-8f2b7c9d0e41', 'Virtual Machine other-vm', 'node1'),
      RoleDouble.new(nil, 'Cluster Group', 'node1')
    ]
    cr, fog, vm, _log = build_cr(fog: fog)
    script_clock(cr)

    assert_raises(ForemanHyperv::StrandIndeterminate) { cr.create_vm(create_attrs) }
    assert_operator fog.role_calls.size, :>, 1, 'an absent answer for us still spends the proof-wait'
    assert_empty fog.teardown_calls
    assert_not vm.calls.include?(:stop)
  end

  # --- the proof-wait shape: a budget, not a schedule ---------------------------

  # The waits are bounded by elapsed time, not a fixed schedule: the first
  # read is immediate, every later wait is one poll gap (or the budget's
  # remainder), and the total never passes the deadline. A role unseen at
  # the deadline is the indeterminate answer — the contract, not a new
  # failure — and the budget is what keeps the create's request time inside
  # the proxy's window however long the cluster takes.
  def test_a_role_never_seen_ends_indeterminate_and_the_wait_never_spends_past_the_budget
    fog = FogDouble.new
    fog.role_values = []
    cr, fog, _vm, _log = build_cr(fog: fog)
    slept = script_clock(cr)

    assert_raises(ForemanHyperv::StrandIndeterminate) { cr.create_vm(create_attrs) }

    budget = ForemanHyperv::ClusterRoles::ROLE_READBACK_BUDGET_SECONDS
    poll = ForemanHyperv::ClusterRoles::ROLE_READBACK_POLL_SECONDS
    assert_operator fog.role_calls.size, :>, 1, 'the proof keeps reading until the budget is spent'
    assert_operator slept.sum, :<=, budget, 'the wait never spends past the budget'
    assert slept.all? { |seconds| seconds <= poll },
           'every wait is one poll gap or the remainder of the budget'
  end

  def test_a_role_seen_on_a_later_read_returns_true_having_waited_one_gap
    role = RoleDouble.new(STRAND_GUID, "Virtual Machine #{VM_NAME}", 'node2')
    fog = FogDouble.new
    fog.role_values = -> { fog.role_calls.size == 1 ? [] : [role] }
    cr, fog, vm, _log = build_cr(fog: fog)
    slept = script_clock(cr)

    assert_same vm, cr.create_vm(create_attrs)

    assert_equal [ForemanHyperv::ClusterRoles::ROLE_READBACK_POLL_SECONDS], slept,
                 'the first miss costs exactly one poll gap; the budget is never spent'
    assert_equal 2, fog.role_calls.size
    assert_includes vm.calls, :start, 'a proven role reaches its start'
  end

  # --- the deterministic post-create path keeps its rollback ---------------------

  # A failure that is certainly NOT a role strand — here a volume the create
  # refuses after the machine already exists — is deterministic: the machine
  # certainly never joined, and the original full-teardown rollback must
  # survive the indeterminate rule.
  def test_a_deterministic_post_create_failure_still_rolls_back_completely
    vm = VmDouble.new
    cr, _fog, _vm, _log = build_cr(vm: vm)
    cr.stubs(:create_volumes).raises(Foreman::Exception, 'the volume create refused')

    error = assert_raises(Foreman::Exception) { cr.create_vm(create_attrs) }
    assert_not error.is_a?(ForemanHyperv::StrandIndeterminate),
               'a deterministic failure is not a strand'
    assert_not_includes vm.calls, :stop,
                        'the strand failed before the start step: the machine is Off, and the ' \
                        'rollback owes an Off machine no stop'
    assert(vm.calls.any? { |call| call.is_a?(Array) && call.first == :destroy },
           'deterministic failures keep rollback')
  end

  # The refusal classes must survive the rescue lists they were placed outside
  # of: an indeterminate create may never be folded into a reported success.
  def test_strand_class_sits_outside_the_folding_rescues
    assert_operator ForemanHyperv::StrandIndeterminate, :<, Foreman::Exception
    assert_not ForemanHyperv::StrandIndeterminate < ActiveRecord::RecordNotFound
    assert_not ForemanHyperv::StrandIndeterminate < Fog::Errors::NotFound
  end
end
