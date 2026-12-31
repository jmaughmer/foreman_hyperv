# frozen_string_literal: true

require 'test_helper'

# PowerManager::Virt wraps find_vm_by_uuid in a hard 15-second Timeout, and
# no fresh WinRM session to a cluster node fits that window: the endpoint
# answers NotFound for clustered machines, the role read and a routed read
# each take far longer than the constructor's budget.
# The window wraps only the constructor, so a machine the cluster routed
# recently answers with ClusterRoutedMachine — nothing dialed until something
# asks, every answer read from the named node, and a refused identity
# re-read through the cluster role exactly once. The route stores the cluster
# NODE NAME, never an address: read_vm_on_node re-resolves override, endpoint,
# or discovered address at dial time, so a moved address re-routes instead of
# dialing a dead IP.
class HypervClusterRoutedMachineTest < ActiveSupport::TestCase
  CR_URL = 'http://node1.example.com:5985/wsman'
  VM_GUID = '94f8b7b0-2a1d-4a1d-9f2e-6c0f1d2e3a4b'
  NODE2 = 'node2'
  OVERRIDE_HOST = '192.0.2.67'
  DISCOVERED_IP = '192.0.2.72'

  # The three fields fog's PSError carries a failed shell out with it.
  ShellOut = Struct.new(:stdout, :stderr, :exitcode)

  # A fog servers collection answering get(); errors shifts one prepared
  # error per call, so a stale-node leg raises before the re-route.
  class ServersDouble
    attr_reader :calls

    def initialize(vm:, errors: [], serve: nil)
      @vm = vm
      @errors = errors
      @serve = serve
      @calls = []
    end

    def get(uuid, computer_name: nil)
      @calls << [uuid, computer_name]
      # The endpoint double names the hosts it serves; any other computer_name
      # is what Winrm#connection measures back as a PSError on the real wire —
      # an endpoint asked for another node's machine must fail, not fudge.
      if @serve&.exclude?(computer_name.to_s.downcase)
        raise Fog::Hyperv::Errors::PSError.new(
          ShellOut.new('', "winrm refuses #{computer_name}", 1),
          'When reading a machine from a node this endpoint does not serve'
        )
      end
      raise @errors.shift unless @errors.empty?

      @vm
    end
  end

  # The endpoint client: its own names only, and a cluster answering the role
  # for one owner when the test says a role exists.
  class FogDouble
    attr_reader :servers
    attr_accessor :role_owner, :supports_clusters, :role_reads

    def initialize(servers, serve: [])
      @servers = servers
      @serve = serve
      @role_reads = 0
      @role_owner = nil
      @supports_clusters = false
    end

    def supports_clusters?
      @supports_clusters
    end

    # The endpoint's self-report: the names the URL rule alone would miss.
    def local_host_names
      @serve
    end

    def cluster_virtual_machine_roles
      fog = self
      Object.new.tap do |roles|
        roles.define_singleton_method(:all) do |_opts|
          fog.role_reads += 1
          fog.role_owner ? [Struct.new(:owner_node).new(fog.role_owner)] : []
        end
      end
    end
  end

  class VmDouble
    attr_reader :saw, :teardowns, :state

    def initialize(state: :Running)
      @state = state
      @saw = []
      @teardowns = []
    end

    def stop(*, **)
      @saw << :stop
      true
    end

    def hard_drives
      []
    end

    def reload
      @saw << :reload
      self
    end

    # Fog::Hyperv::Compute::Server#teardown takes ONLY keyword arguments
    # (delete_vhd_paths:, underlying:, remove_cluster_role:); a proxy that
    # folds them into a positional hash dies as ArgumentError "given 1,
    # expected 0" — a host delete destroyed through a cluster-routed machine
    # raised exactly that.
    def teardown(delete_vhd_paths: [], underlying: false, remove_cluster_role: false)
      @teardowns << { delete_vhd_paths: delete_vhd_paths, underlying: underlying,
                      remove_cluster_role: remove_cluster_role }
      true
    end
  end

  setup do
    @vm = VmDouble.new
    @servers = ServersDouble.new(vm: @vm, serve: ['node1.example.com', 'node1'])
    @endpoint = FogDouble.new(@servers, serve: ['node1.example.com', 'node1'])
    @node_servers = ServersDouble.new(vm: @vm)
    @node_client = FogDouble.new(@node_servers)
    @cr = ForemanHyperv::Hyperv.new(name: 'test-cr', url: CR_URL, user: 'u', password: 'p')
    @cr.stubs(:id).returns(7)
    @cr.stubs(:client).returns(@endpoint)
    @cr.stubs(:bootdisk_ride).returns(stub(active?: nil, abandon: nil, read_file: nil, machine_proxy: nil))
    # The default route is the discovered-address arm: node2 is neither the
    # endpoint's own node nor overridden, and its client-role address is the
    # one the discovery would answer.
    @cr.stubs(:client_for_node).returns(@node_client)
    @cr.node_routing.stubs(:discovered_address).with(NODE2).returns(DISCOVERED_IP)
  end

  teardown do
    # The scoped test re-stubs the id after warming, so drop under the id the
    # warm actually used: a leaked warm route would hand the next test a lazy
    # machine it never asked for.
    @cr.stubs(:id).returns(7)
    @cr.drop_cluster_route(VM_GUID)
  end

  def warm
    @cr.cache_cluster_route(VM_GUID, NODE2)
  end

  def test_a_warmed_route_answers_the_finder_without_dialing_anything
    warm

    machine = ForemanHyperv::PowerWindow.open { @cr.find_vm_by_uuid(VM_GUID) }

    assert_kind_of ForemanHyperv::ClusterRoutedMachine, machine
    assert_empty @servers.calls,
                 'the Virt constructor window is the whole budget: the finder must answer without a call'
    assert_empty @node_servers.calls
    refute machine.nil?, 'a machine is never the NotFound the endpoint answered'
  end

  # The status window is a different span: the Hosts-page badge's timeout,
  # whose budget the fleet snapshot spends for the WHOLE page — so the finder
  # answers the window's stand-in there, ahead of the warm route (which stays
  # the Virt constructor's answer).
  def test_the_status_window_answers_the_power_stand_in_ahead_of_the_warm_route
    warm

    machine = ForemanHyperv::StatusWindow.open { @cr.find_vm_by_uuid(VM_GUID) }

    assert_kind_of ForemanHyperv::StatusMachine, machine
    assert_empty @servers.calls, 'the stand-in answers from the window, never from a dial'
    assert_empty @node_servers.calls
  end

  # Outside the constructor there is no Timeout to dodge: every other caller
  # (the VM tab, the writers) gets the real routed read and its real NotFound.
  def test_outside_the_power_window_a_warm_route_answers_the_eager_routed_read
    warm
    real = VmDouble.new(state: :Off)
    @cr.stubs(:read_routed_vm).with(VM_GUID, NODE2).returns(real)

    machine = @cr.find_vm_by_uuid(VM_GUID)

    assert_same real, machine
  end

  def test_a_vanished_machine_raises_record_not_found_from_the_finder_and_the_attributes_answer_empty
    # Core's finder contract: a confirmed miss is ActiveRecord::RecordNotFound,
    # which is what vm_compute_attributes_for swallows to its empty hash.
    @cr.stubs(:find_vm_by_uuid_core).raises(Fog::Errors::NotFound.new('gone'))
    @cr.stubs(:vm_from_cluster_owner).returns(nil)

    assert_raises(ActiveRecord::RecordNotFound) { @cr.find_vm_by_uuid(VM_GUID) }
    assert_equal({}, @cr.vm_compute_attributes_for(VM_GUID))
  end

  def test_id_and_identity_answer_the_uuid_without_a_dial
    warm

    machine = ForemanHyperv::PowerWindow.open { @cr.find_vm_by_uuid(VM_GUID) }

    assert_equal VM_GUID, machine.id
    assert_equal VM_GUID, machine.identity
    assert_empty @servers.calls
    assert_empty @node_servers.calls,
                 'a caller comparing identities must never pay a routed read'
  end

  def test_capability_checks_answer_from_the_model_class_without_a_dial
    warm

    machine = ForemanHyperv::PowerWindow.open { @cr.find_vm_by_uuid(VM_GUID) }

    assert_equal true, machine.present?,
                 'present? rides respond_to?(:empty?), which the class answers without the machine'
    assert_equal true, machine.respond_to?(:start)
    assert_equal true, machine.respond_to?(:load_display_summary!)
    assert_equal false, machine.respond_to?(:no_such_method)
    assert_empty @servers.calls
    assert_empty @node_servers.calls
    assert_equal 0, @endpoint.role_reads,
                 'a capability check must never pay a routed read, a role read, or a dial'
  end

  def test_the_ride_claim_outranks_the_cached_route
    warm
    ride = stub(active?: { 'node' => 'NODE2' })
    ride.stubs(:machine_proxy).with(VM_GUID).returns(ForemanHyperv::BootdiskRideMachine.new(@cr, VM_GUID))
    @cr.stubs(:bootdisk_ride).returns(ride)

    assert_kind_of ForemanHyperv::BootdiskRideMachine, @cr.find_vm_by_uuid(VM_GUID)
  end

  def test_without_a_warmed_route_the_finder_reads_eagerly_as_before
    real = VmDouble.new
    @cr.stubs(:find_real_vm_by_uuid).returns(real)

    assert_same real, @cr.find_vm_by_uuid(VM_GUID)
    assert_empty @servers.calls
  end

  # The route names a NODE; the read resolves how to dial it. The endpoint
  # double refuses foreign names exactly as the real transport does, so this
  # test failing on a PSError IS the routing assertion.
  def test_reads_and_writes_reach_the_named_node_once_and_stay_there
    warm

    machine = ForemanHyperv::PowerWindow.open { @cr.find_vm_by_uuid(VM_GUID) }

    assert_equal :Running, machine.state
    assert_equal true, machine.stop
    assert_equal [[VM_GUID, DISCOVERED_IP]], @node_servers.calls,
                 'one routed read serves the machine until its owner changes'
    assert_empty @servers.calls,
                 'the endpoint was never asked for node2, its IP, or its name'
    assert_includes @vm.saw, :stop
  end

  def test_reload_passes_through_so_fresh_state_is_a_fresh_read
    warm
    machine = ForemanHyperv::PowerWindow.open { @cr.find_vm_by_uuid(VM_GUID) }

    machine.reload

    assert_includes @vm.saw, :reload,
                    'PowerManager reloads before every state read; the routed row does that, honestly'
  end

  def test_a_refused_node_re_reads_through_the_role_and_replaces_the_route
    warm
    stale = ServersDouble.new(vm: @vm, errors: [Fog::Errors::NotFound.new('gone from the cached node')])
    @cr.stubs(:client_for_node).returns(FogDouble.new(stale))
    rerouted = VmDouble.new(state: :Off)
    @cr.expects(:vm_from_cluster_owner).with(VM_GUID).returns(rerouted)

    machine = ForemanHyperv::PowerWindow.open { @cr.find_vm_by_uuid(VM_GUID) }

    assert_equal :Off, machine.state
    assert_nil @cr.cluster_route_identity(VM_GUID),
               'the refused route is dropped; only the role-reread path may warm a new one'
  end

  # A cached node whose address no longer resolves raises OperationRefused
  # from discovery; that is a stale route too, not a verdict on the machine.
  def test_a_node_that_no_longer_resolves_is_answered_as_a_stale_route
    warm
    @cr.node_routing.stubs(:discovered_address).with(NODE2)
       .raises(ForemanHyperv::OperationRefused.new('the cluster answered no client-role address'))
    rerouted = VmDouble.new(state: :Off)
    @cr.stubs(:vm_from_cluster_owner).returns(rerouted)

    machine = ForemanHyperv::PowerWindow.open { @cr.find_vm_by_uuid(VM_GUID) }

    assert_equal :Off, machine.state
  end

  def test_a_refused_node_with_no_role_owner_raises_the_machine_level_error
    warm
    stale = ServersDouble.new(vm: @vm, errors: [Fog::Errors::NotFound.new('gone from the cached node')])
    @cr.stubs(:client_for_node).returns(FogDouble.new(stale))
    @cr.stubs(:vm_from_cluster_owner).returns(nil)

    machine = ForemanHyperv::PowerWindow.open { @cr.find_vm_by_uuid(VM_GUID) }

    assert_raises(Fog::Errors::NotFound) { machine.state }
  end

  def test_keyword_arguments_reach_the_routed_model_as_keywords_not_a_positional_hash
    warm

    machine = ForemanHyperv::PowerWindow.open { @cr.find_vm_by_uuid(VM_GUID) }

    assert_equal true, machine.teardown(delete_vhd_paths: ['C:\vhd1.vhdx'], underlying: true)
    assert_equal [{ delete_vhd_paths: ['C:\vhd1.vhdx'], underlying: true, remove_cluster_role: false }],
                 @vm.teardowns,
                 'Ruby 3 keeps keywords and positional hashes apart: fog teardown accepts only ' \
                 'keywords, and a proxy that folds them over dies mid-destroy'
  end

  def test_the_route_cache_is_scoped_to_the_machine
    warm
    @cr.stubs(:id).returns(8)

    assert_nil @cr.cluster_route_identity(VM_GUID),
               'one compute resource must not answer another resource\'s machine'
  end

  # The key is downcased at write AND read: core hands the finder a GUID whose
  # case follows whoever created the machine, and a case-mismatched lookup is
  # a silently cold cache on every request.
  def test_the_route_lookup_is_case_insensitive_on_the_uuid
    @cr.cache_cluster_route(VM_GUID.upcase, NODE2)

    assert_equal NODE2, @cr.cluster_route_identity(VM_GUID.downcase)

    @cr.drop_cluster_route(VM_GUID.downcase)

    assert_nil @cr.cluster_route_identity(VM_GUID.upcase)
  end

  # The role warm is the origin of every route: it stores the node NAME the
  # cluster answered — an override host or discovered IP stored instead would
  # outlive its own address change. The override arm then answers the next
  # read through the node's own client without paying a second role read.
  def test_the_role_warm_stores_the_node_name_and_the_override_arm_answers_the_next_read
    @endpoint.role_owner = 'NODE2'
    @endpoint.supports_clusters = true
    override_cr = ForemanHyperv::Hyperv.new(name: 'test-cr', url: CR_URL, user: 'u', password: 'p',
                                            hyperv_node_overrides: "node2 = #{OVERRIDE_HOST}:5986")
    override_cr.stubs(:id).returns(7)
    override_cr.stubs(:client).returns(@endpoint)
    override_cr.stubs(:bootdisk_ride).returns(stub(active?: nil, abandon: nil, read_file: nil, machine_proxy: nil))
    override_cr.stubs(:client_for_node).returns(@node_client)
    override_cr.node_routing.expects(:discovered_address).never

    assert_kind_of VmDouble, override_cr.send(:vm_from_cluster_owner, VM_GUID)
    assert_equal NODE2, override_cr.cluster_route_identity(VM_GUID)
    assert_equal [[VM_GUID, OVERRIDE_HOST]], @node_servers.calls,
                 'the override host dials through the node client, not the endpoint'
    assert_empty @servers.calls, 'the endpoint client was never asked for the foreign machine'

    role_reads_after_warm = @endpoint.role_reads
    lazy = ForemanHyperv::PowerWindow.open { override_cr.find_vm_by_uuid(VM_GUID) }
    assert_kind_of ForemanHyperv::ClusterRoutedMachine, lazy
    assert_equal :Running, ForemanHyperv::PowerWindow.open { override_cr.find_vm_by_uuid(VM_GUID) }.state
    assert_equal role_reads_after_warm, @endpoint.role_reads,
                 'the warm route re-resolves the name; it pays no second role read'
    assert_equal [[VM_GUID, OVERRIDE_HOST], [VM_GUID, OVERRIDE_HOST]], @node_servers.calls
  end

  # The discovered-address case of the same warm: node2 with no override and
  # not served by the endpoint is dialed at its cluster client-role address.
  def test_the_role_warm_dials_the_discovered_address_and_warms_the_name
    @endpoint.role_owner = 'NODE2'
    @endpoint.supports_clusters = true

    assert_kind_of VmDouble, @cr.send(:vm_from_cluster_owner, VM_GUID)

    assert_equal NODE2, @cr.cluster_route_identity(VM_GUID)
    assert_equal [[VM_GUID, DISCOVERED_IP]], @node_servers.calls
    assert_empty @servers.calls,
                 'the endpoint double would have raised PSError had it been dialed for node2'
  end

  # A destroyed machine's route is a promise to dial a node holding nothing;
  # destroy drops it so the next finder reads the truth, not the machine that
  # was.
  def test_destroy_drops_the_route_so_a_later_find_is_not_the_dead_machine
    warm
    @cr.stubs(:standalone_destroy_state).returns(:standalone)
    @cr.stubs(:storage_roots).returns([])
    @cr.stubs(:folder_deletion_path).returns(nil)
    @cr.stubs(:checkpoint_verdict).returns(:absent)
    @cr.stubs(:find_real_vm_by_uuid).returns(nil)

    assert_equal true, @cr.destroy_vm(VM_GUID)

    assert_nil @cr.cluster_route_identity(VM_GUID)
    refute_kind_of ForemanHyperv::ClusterRoutedMachine, @cr.find_vm_by_uuid(VM_GUID)
    assert_equal [{ delete_vhd_paths: [], underlying: false, remove_cluster_role: false }], @vm.teardowns,
                 'the destroy ran exactly one routed teardown before dropping the route'
  end
end
