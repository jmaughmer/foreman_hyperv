# frozen_string_literal: true

require 'test_helper'

# the compute resource's VM list must say HOW a machine is registered —
# held by the cluster, or a bare registration on a node — because the two need
# opposite cleanups, and the list currently prints neither.
#
# The shape this solves: an operator deleted a machine
# through Failover Cluster Manager, which released the cluster role and left the
# VM registration behind on the node. Foreman's instance list — a live fog read,
# this provider caches nothing — kept showing a machine that looked exactly like
# a healthy one. "Computer: NODE1" describes which node answered the read,
# not who owns the machine, so nothing on the row distinguished a clustered VM
# from an unhosted leftover sitting on C:\ClusterStorage.
#
# What this suite pins, in the order the claims get stronger:
#
#   1. the cluster's OWN answer decides "clustered": a role names the machine
#      (by GUID, case-insensitively — fog's -VMId filter is case-insensitive
#      too — or, when the id field is empty as it can be on real hosts, by the
#      group name the cluster builds from the machine's name);
#   2. "no role" means "no role" only when the cluster ANSWERED. A cluster that
#      raises answers :unknown and never a
#      stand-alone verdict: fog keeps its own tri-state precisely because "no
#      role" is the answer that licenses disk removal, and a display column is
#      not the place to flatten it. An endpoint that answers the cluster question
#      with "I am not a cluster" has disproven the question instead, and prints
#      the true stand-alone;
#   3. the leftover signature — no role, and config on a Cluster Shared Volume
#      — is called what it is, because that combination cannot be produced by a
#      healthy lifecycle: a machine created by this plugin on cluster storage
#      gets a role , and a machine the cluster released without being
#      deleted keeps the path and loses the role;
#   4. one page renders one cluster read, not one per row (a per-VM role probe
#      costs 2–8 s here, and the page lists every machine the node answers);
#   5. a FLAPPED read is retried before it becomes a verdict. fog's
#      supports_clusters? answers nil when it could not tell (a transport
#      error), so one WinRM hiccup prints "Unknown" — never "Stand-alone"
#      for a clustered machine (a fresh instance read
#      correctly). A confident answer IS the verdict (fog memoises a
#      confident false, so a second probe would read the memo); only a nil
#      earns one re-ask a pause later — nil followed by a yes is a flap,
#      two nils stay unknown. The roles read retries once on a raise for
#      the same reason.
class HypervRegistrationColumnTest < ActiveSupport::TestCase
  HOST = 'node1'
  CR_URL = "http://#{HOST}:5985/wsman".freeze
  VM_WEB01 = '3323c48a-a1bb-4609-b25d-b02013bc701f'
  LEFTOVER = '55fa093f-1d2e-413c-a945-a505b8f4a46e'
  CSV = 'C:\ClusterStorage\Volume1'

  setup do
    # The flap retry really sleeps between attempts; the suite pins the
    # CALLS, never the clock (any_instance so the pre-existing tests that
    # walk a retry path — stand-alone confirmation, raising roles — do
    # not each add seconds to every seed run).
    ForemanHyperv::Hyperv.any_instance.stubs(:flap_pause)
  end

  # A cluster role exactly as fog's ClusterVirtualMachineRole answers it: the
  # group name the cluster builds ("Virtual Machine <machine name>"
  # prefix), the documented virtual_machine_id, and the node that owns it now.
  RoleDouble = Struct.new(:name, :virtual_machine_id, :owner_node, :auto_failback, keyword_init: true)

  # The roles collection, counting every read so the batch claim is observable.
  class RolesDouble
    attr_reader :calls

    def initialize(roles, raise_error: nil)
      @roles = roles
      @raise_error = raise_error
      @calls = 0
    end

    def all(_filters = nil)
      @calls += 1
      raise @raise_error if @raise_error

      @roles
    end
  end

  class FogDouble
    def initialize(roles_collection)
      @roles_collection = roles_collection
    end

    def cluster_virtual_machine_roles
      @roles_collection
    end

    def supports_clusters?
      true
    end
  end

  # A fog client on a stand-alone host: the cluster vocabulary is there, and the
  # endpoint answers that it is not a cluster.
  class NonClusterFogDouble < FogDouble
    def supports_clusters?
      false
    end
  end

  # a probe whose answers are scripted in order. fog's Real#supports_clusters?
  # answers nil when it could not tell (a transport error), so the scripted
  # sequence pins the plugin's tri-state handling: a nil earns one re-ask
  # (a flap's second probe says yes; two nils stay unknown), while a
  # confident answer is the verdict with no second probe.
  # fog's Real#supports_clusters? memoises a confident answer and never the
  # nil: the double counts the WIRE probes, so a second read of a memoised
  # verdict costs nothing here either.
  class FlappingProbeFogDouble < FogDouble
    attr_reader :probe_calls

    def initialize(roles_collection, probe_answers)
      super(roles_collection)
      @probe_answers = probe_answers
      @probe_calls = 0
      @memo = nil
    end

    def supports_clusters?
      return @memo unless @memo.nil?

      @probe_calls += 1
      @memo = @probe_answers[[@probe_calls - 1, @probe_answers.size - 1].min]
    end
  end

  # the roles read raising a SCRIPTED number of times before it
  # answers (a raising-forever read stays on RolesDouble#raise_error).
  class FlappingRolesDouble
    attr_reader :calls

    def initialize(roles, raise_times:)
      @roles = roles
      @raise_times = raise_times
      @calls = 0
    end

    def all(_filters = nil)
      @calls += 1
      if @raise_times.positive?
        @raise_times -= 1
        raise Timeout::Error
      end
      @roles
    end
  end

  # The listed machine: the three attributes the column reads.
  VmDouble = Struct.new(:id, :name, :path, :computer_name, keyword_init: true)

  def build_cr(fog)
    cr = ForemanHyperv::Hyperv.new(name: 'test-cr', url: CR_URL, user: 'u', password: 'p')
    cr.stubs(:client).returns(fog)
    cr
  end

  # The machine the acceptance row created: a role, and the node that owns it.
  def clustered_vm
    VmDouble.new(id: VM_WEB01, name: 'web-vm01.example.com', path: "#{CSV}\\web-vm01.example.com",
                 computer_name: HOST)
  end

  # The machine the operator released from the cluster and never deleted: same
  # storage class, no role (the cluster answered with only its core
  # WMI resource while Get-VM on the node still answered this VM).
  def leftover_vm
    VmDouble.new(id: LEFTOVER, name: 'leftover.example.com', path: "#{CSV}\\leftover.example.com",
                 computer_name: HOST)
  end

  def standalone_vm
    VmDouble.new(id: 'cccc1111-2222-3333-4444-555566667777', name: 'plain.example.com',
                 path: 'C:\Users\Public\Documents\Hyper-V\Virtual hard disks', computer_name: HOST)
  end

  def test_a_machine_the_cluster_names_by_guid_reads_as_clustered_with_its_owner
    # The cluster reports ids upper-case ('Microsoft:47BCF071-75B6-…');
    # the plugin holds lower-case GUIDs, so the join must not be case-sensitive.
    roles = [RoleDouble.new(name: 'Virtual Machine web-vm01.example.com',
                            virtual_machine_id: VM_WEB01.upcase, owner_node: 'NODE2')]
    registration = build_cr(FogDouble.new(RolesDouble.new(roles))).vm_registration(clustered_vm)

    assert_equal :clustered, registration.state,
                 'the cluster holds a role for this exact GUID: the machine fails over with the cluster'
    assert_equal 'NODE2', registration.owner_node,
                 'the column must name the node that OWNS the machine, not the node that answered the read ' \
                 '(computer_name is the reader and goes stale on a live move)'
  end

  def test_a_role_answering_no_id_still_counts_when_the_group_name_names_the_machine
    # fog's own readback accepts this shape: the id field is reported on
    # ClusterGroup but undocumented, so it may be empty on a real host.
    roles = [RoleDouble.new(name: "Virtual Machine #{clustered_vm.name}", virtual_machine_id: nil,
                            owner_node: 'NODE1')]
    registration = build_cr(FogDouble.new(RolesDouble.new(roles))).vm_registration(clustered_vm)

    assert_equal :clustered, registration.state,
                 'an empty id field is not an absent role: the group name the cluster builds from the ' \
                 'machine name is the documented identity behind it'
  end

  def test_a_registration_on_cluster_storage_without_a_role_is_called_a_leftover
    registration = build_cr(FogDouble.new(RolesDouble.new([]))).vm_registration(leftover_vm)

    assert_equal :clustered_storage_without_role, registration.state,
                 'a machine on a Cluster Shared Volume with no role is the fingerprint of a release ' \
                 'without a delete (Failover Cluster Manager leaves exactly this behind) — and it is ' \
                 'the row an operator is cleaning up, so the list has to be able to say it'
  end

  def test_a_machine_off_cluster_storage_without_a_role_is_standalone
    registration = build_cr(FogDouble.new(RolesDouble.new([]))).vm_registration(standalone_vm)

    assert_equal :standalone, registration.state,
                 'the same absent role on a node-local path is a healthy stand-alone machine, ' \
                 'and must not be flagged as cleanup for anyone'
  end

  def test_a_cluster_that_raises_is_unknown_and_never_standalone
    roles = RolesDouble.new([], raise_error: Timeout::Error)
    registration = build_cr(FogDouble.new(roles)).vm_registration(clustered_vm)

    assert_equal :unknown, registration.state,
                 'a cluster that could not answer is not a cluster that answered "no role": fog keeps ' \
                 'that tri-state precisely because "no role" licenses disk removal, and the list is ' \
                 'where an operator decides what to delete'
  end

  def test_a_proven_non_cluster_endpoint_reads_as_stand_alone
    registration = build_cr(NonClusterFogDouble.new(RolesDouble.new([]))).vm_registration(standalone_vm)

    assert_equal :standalone_no_cluster, registration.state,
                 'an endpoint that answers the cluster question with "I am not a cluster" has proven ' \
                 'the absence: every machine it holds is stand-alone by definition, and that is the ' \
                 'useful true thing to print — not a shrug over a healthy machine'
  end

  def test_a_machine_with_no_id_cannot_be_asked_about
    cr = build_cr(FogDouble.new(RolesDouble.new([])))
    registration = cr.vm_registration(VmDouble.new(id: nil, name: 'x', path: CSV))

    assert_equal :unknown, registration.state,
                 'with nothing to key on the answer is "not asked", not "no role"'
  end

  def test_one_page_render_reads_the_cluster_once_not_once_per_machine
    roles = RolesDouble.new([RoleDouble.new(name: 'Virtual Machine web-vm01.example.com',
                                            virtual_machine_id: VM_WEB01, owner_node: 'NODE2')])
    cr = build_cr(FogDouble.new(roles))

    [clustered_vm, leftover_vm, standalone_vm].each { |vm| cr.vm_registration(vm) }

    assert_equal 1, roles.calls,
                 'the role question is a cluster-wide read: one call answers every machine on the page, ' \
                 'and a per-machine probe would multiply a 2-8 s round trip by the row count'
  end

  def test_the_labels_say_what_the_operator_can_do_with_each_row
    user1s_role = RoleDouble.new(name: 'Virtual Machine web-vm01.example.com',
                                 virtual_machine_id: VM_WEB01, owner_node: 'NODE2')
    clustered = build_cr(FogDouble.new(RolesDouble.new([user1s_role]))).vm_registration(clustered_vm)
    leftover = build_cr(FogDouble.new(RolesDouble.new([]))).vm_registration(leftover_vm)
    standalone = build_cr(FogDouble.new(RolesDouble.new([]))).vm_registration(standalone_vm)
    unknown = build_cr(FogDouble.new(RolesDouble.new([], raise_error: Timeout::Error))).vm_registration(standalone_vm)

    assert_includes clustered.label, 'owner NODE2',
                    'the clustered row names the OWNING node: the Computer column already prints the ' \
                    'node that answered, and two columns agreeing on the reader is how a live move ' \
                    'goes unnoticed'
    assert_equal :clustered, clustered.state, 'a clustered machine is a healthy machine'
    assert_includes leftover.label, 'no cluster role'
    assert_equal :clustered_storage_without_role, leftover.state,
                 'the leftover is the row the operator came to clean up: it is the state the index ' \
                 'column flags, and it must not sit in the table wearing the same face as a healthy one'
    assert_equal :standalone, standalone.state, "a stand-alone machine on its own node is nobody's cleanup"
    assert_equal :unknown, unknown.state, 'an unreadable cluster must not read as a healthy verdict'
  end

  # ---- the role index survives a WinRM flap ----

  def test_a_single_flapped_cluster_probe_never_prints_stand_alone_for_a_clustered_machine
    user1s_role = RoleDouble.new(name: 'Virtual Machine web-vm01.example.com',
                                 virtual_machine_id: VM_WEB01, owner_node: 'NODE2')
    roles = RolesDouble.new([user1s_role])
    fog = FlappingProbeFogDouble.new(roles, [nil, true])
    cr = build_cr(fog)
    cr.expects(:flap_pause).once

    registration = cr.vm_registration(clustered_vm)

    assert_equal :clustered, registration.state,
                 'a probe fog could not answer is a transport hiccup, not a cluster verdict: the plugin ' \
                 'observed this live — a clustered machine printed Stand-alone for one page load ' \
                 'and read correctly on the next instance'
    assert_equal 2, fog.probe_calls, 'the unknown gets exactly one confirmation probe'
    assert_equal 1, roles.calls, 'once the re-probe says cluster, the roles are read normally'
  end

  def test_a_confident_no_is_the_stand_alone_verdict_with_no_second_probe
    roles = RolesDouble.new([])
    fog = FlappingProbeFogDouble.new(roles, [false])
    cr = build_cr(fog)

    registration = cr.vm_registration(standalone_vm)

    assert_equal :standalone_no_cluster, registration.state,
                 'a host that answers no HAS disproven the cluster — and fog memoises the ' \
                 'confident answer, so a second probe would read the memo after a wasted pause'
    assert_equal 1, fog.probe_calls, 'a confident answer IS the verdict; the retry must not spin'
    assert_equal 0, roles.calls, 'a stand-alone endpoint is never asked for roles, before or after'
  end

  def test_two_probes_fog_could_not_answer_stay_unknown
    roles = RolesDouble.new([])
    fog = FlappingProbeFogDouble.new(roles, [nil, nil])
    cr = build_cr(fog)
    cr.expects(:flap_pause).once

    registration = cr.vm_registration(clustered_vm)

    assert_equal :unknown, registration.state,
                 'two answers fog could not make are unknown, never a stand-alone verdict: ' \
                 'the tri-state survives the confirmation probe'
    assert_equal 2, fog.probe_calls, 'the unknown earns exactly one re-ask'
    assert_equal 0, roles.calls, 'an unknown membership is never asked for roles'
  end

  def test_a_roles_read_that_raises_once_answers_with_the_retry_not_unknown
    user1s_role = RoleDouble.new(name: 'Virtual Machine web-vm01.example.com',
                                 virtual_machine_id: VM_WEB01, owner_node: 'NODE2')
    roles = FlappingRolesDouble.new([user1s_role], raise_times: 1)
    cr = build_cr(FogDouble.new(roles))
    cr.expects(:flap_pause).once

    registration = cr.vm_registration(clustered_vm)

    assert_equal :clustered, registration.state,
                 'the same flap that mislabels via the probe also kills the roles read outright; ' \
                 'one retry absorbs it and the page shows the truth instead of Unknown'
    assert_equal 2, roles.calls, 'exactly one retry of the raising read'
  end

  def test_a_roles_read_that_keeps_raising_stays_unknown_at_exactly_the_capped_attempts
    roles = FlappingRolesDouble.new([], raise_times: 2)
    cr = build_cr(FogDouble.new(roles))

    registration = cr.vm_registration(clustered_vm)

    assert_equal :unknown, registration.state,
                 'a flap that outlives the retry answers what it answers today: could not ' \
                 'answer — never a stand-alone verdict, which licenses disk removal'
    assert_equal 2, roles.calls, 'the cap is the cap: two attempts, no more, no page-turn spin'
  end

  def test_a_healthy_endpoint_pays_the_flap_retry_nothing
    user1s_role = RoleDouble.new(name: 'Virtual Machine web-vm01.example.com',
                                 virtual_machine_id: VM_WEB01, owner_node: 'NODE2')
    roles = RolesDouble.new([user1s_role])
    fog = FlappingProbeFogDouble.new(roles, [true])
    cr = build_cr(fog)
    cr.expects(:flap_pause).never

    registration = cr.vm_registration(clustered_vm)

    assert_equal :clustered, registration.state
    assert_equal 1, fog.probe_calls, 'a yes is never re-asked: the healthy page costs what it cost before'
    assert_equal 1, roles.calls, 'and the one-read-per-page guarantee stands untouched'
  end

  # ---- the SCVMM verdict: the machine's own row, the cached fabric --------------

  def build_scvmm_cr
    cr = ForemanHyperv::Hyperv.new(name: 'scvmm-cr', url: 'http://vmm.example:5985/wsman',
                                   user: 'u', password: 'p')
    cr.hyperv_management_mode = 'scvmm'
    cr
  end

  def scvmm_vm(is_clustered:, computer_name: 'node1', id: VM_WEB01)
    stub('vm', id: id, computer_name: computer_name, is_clustered: is_clustered)
  end

  def test_an_scvmm_machine_the_row_calls_clustered_carries_the_fabric_cluster
    cr = build_scvmm_cr
    cr.stubs(:scvmm_host_row_for_vm).returns(computer_name: 'node1', host_cluster_id: 'cluster-1')
    cr.stubs(:scvmm_cluster_name_for_host).returns('hv-cluster.example.com')

    registration = cr.vm_registration(scvmm_vm(is_clustered: true))

    assert_equal :clustered, registration.state
    assert_equal 'hv-cluster.example.com', registration.cluster_name
    assert_equal 'node1', registration.owner_node
  end

  def test_an_scvmm_machine_the_row_calls_bare_is_stand_alone_on_its_node
    cr = build_scvmm_cr
    cr.stubs(:scvmm_host_row_for_vm).returns(computer_name: 'node1')

    registration = cr.vm_registration(scvmm_vm(is_clustered: false))

    assert_equal :standalone, registration.state
    assert_equal 'node1', registration.owner_node
  end

  def test_an_scvmm_machine_the_fabric_cannot_place_is_bare_stand_alone
    cr = build_scvmm_cr
    cr.stubs(:scvmm_host_row_for_vm).returns(nil)

    registration = cr.vm_registration(scvmm_vm(is_clustered: false))

    assert_equal :standalone_no_cluster, registration.state
  end

  def test_an_scvmm_machine_with_no_id_cannot_be_asked_about
    cr = build_scvmm_cr

    assert_equal :unknown, cr.vm_registration(scvmm_vm(is_clustered: true, id: nil)).state
  end
end
