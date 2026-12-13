# frozen_string_literal: true

require 'test_helper'

# the placement becomes fog's, and the WinRM waits become said.
#
# The contract made fog the ONE place that composes a
# machine's disk folder: the declared placement_path replaces the node's disk
# root outright when absolute, and every shape that used to answer a RELATIVE
# join — a relative placement folder, a host answering no disk/config root, an
# unresolvable computer — is refused there by name instead. But under Foreman
# the plugin's own prepended fog_extensions shim still answered placement_path
# through a plain attr_accessor and joined the disk path itself, so fog's
# refused join only ever ran for machines WITHOUT placement. The failure this
# suite pins is that shim's join fed a placement folder with no root in it.
# This suite pins the retirement:
#
#   1. the placement rides the model through fog's own declared attribute —
#      named in the servers.new attributes, before the machine is built —
#      and re-asserted exactly once when the host create answer merges back
#      over the model and erases it (without the re-assert the first create
#      put the disk at the host's own disk root);
#   2. the plugin shim answers NOTHING for placement: no accessor, no
#      build_vhd_path override, and the build_vhd_path a prepended server
#      carries is fog's own method again;
#   3. the stand-alone machine names no placement and keeps fog's host-root
#      default (and the hypervisor-path config fallback) exactly as the contract
#      left it;
#   4. every Fog::Compute the resource composes — its own client and each
#      per-node client — says the WinRM waits fog only ever sends when
#      configured: the gem's own 60/70 s caps sat under the
#      >=90 s margin the plan chose over the NTLM/fresh-connection
#      worst case, and a stalled cold cluster read must END (partial, and
#      then refused) at this cap rather than at whatever the gem guesses.
class HypervPlacementWiringTest < ActiveSupport::TestCase
  HOST = 'node1'
  VOL1 = 'C:\ClusterStorage\Volume1'
  VM_NAME = 'placement-row'
  CR_URL = "http://#{HOST}:5985/wsman".freeze

  # The machine fog's servers.new builds. It records the CONSTRUCTOR
  # attributes exactly as they arrived (that is the the contract claim), carries
  # placement the way fog-core does (a declared attribute merged at
  # construction), has create() answer the way really does — the
  # host's New-VM reply merges back over the model and knows no placement,
  # so the merge erases it (the disk fell to the host's own disk root) — and
  # records every placement_path=
  # writer call after construction.
  class PlacementVm
    # the plugin's fog extension gives every fog server this accessor;
    # a double of that class answers to it too.
    attr_accessor :switch_name_resolver
    attr_reader :new_attributes, :create_kwargs, :placement_writes, :generation, :placement_path
    attr_accessor :switch_name_resolver, :path

    def initialize(attributes)
      @new_attributes = (attributes || {}).dup
      @placement_writes = []
      @placement_path = @new_attributes[:placement_path]
      @generation = :BIOS
    end

    def name
      @new_attributes[:name]
    end

    def computer_name
      @new_attributes[:computer_name]
    end

    # The compound-era machine carries the identity the create asked for.
    def computer_name=(value)
      @new_attributes[:computer_name] = value
    end

    def network_adapters
      @network_adapters ||= Struct.new(:rows) { def all(_opts = {}) = rows }.new([])
    end

    def teardown(**_kwargs); end

    def placement_path=(value)
      @placement_writes << value
      @placement_path = value
    end

    def create(**attrs)
      @create_kwargs = attrs
      # fog's create merges the host answer over the model by return fields,
      # and the host answers placement as an EMPTY STRING — empty is fog's own
      # "no placement", so the merge
      # erases the named folder.
      @placement_path = ''
    end

    def persisted?
      true
    end

    def start; end
  end

  class PlacementServers
    attr_reader :built

    def new(attributes = nil)
      @built = PlacementVm.new(attributes)
    end

    # The compound's rehydrate: the answer's rows become the machine model.
    def load(rows)
      Array(rows).map { |row| PlacementVm.new(row) }
    end
  end

  class PlacementFog
    attr_reader :servers, :compound_calls

    def initialize
      @servers = PlacementServers.new
      @compound_calls = []
    end

    # The compound create: one call composes the whole machine.
    def new_vm_compound(**attrs)
      @compound_calls << attrs
      { vm: { id: 'placement-guid', name: attrs[:name], state: 'Off' },
        network_adapters: [], hard_drives: [], role_added: false }
    end
  end

  def build_cr(fog: PlacementFog.new, overrides: nil)
    cr = ForemanHyperv::Hyperv.new(name: 'test-cr', url: CR_URL, user: 'u', password: 'p')
    cr.hyperv_node_overrides = overrides if overrides
    cr.stubs(:client).returns(fog)
    cr.stubs(:hypervisor).returns(stub('hypervisor', name: HOST, virtual_machine_path: 'C:\VMs',
                                                     virtual_hard_disk_path: 'C:\VMs\Disks'))
    cr.stubs(:validate_interfaces)
    cr.stubs(:validate_volumes)
    [cr, fog]
  end

  # ---- 1. the placement rides the declared fog attribute at construction ----

  def test_a_clustered_create_names_the_placement_in_the_servers_new_attributes
    fog = PlacementFog.new
    cr, = build_cr(fog: fog)
    cr.stubs(:cluster_named).returns(stub('cluster', name: 'mock-cluster'))
    cr.stubs(:placement_storage).returns(
      ForemanHyperv::Hyperv::ApiStorageDomain.new('Cluster Volume1', VOL1, 100, 50, 50)
    )
    cr.stubs(:validate_placement!)
    cr.stubs(:clusterize?).returns(false)

    vm = cr.create_vm(name: VM_NAME, cluster_name: 'mock-cluster', start: '0', generation: 2,
                      memory_startup: '512', processor_count: '1',
                      dynamic_memory_enabled: '0', notes: 'placement')

    assert_equal VOL1, fog.compound_calls.first[:path],
                 'the placed create’s config root is the placed volume — the compound composes ' \
                 'the machine folder and every disk path from it, in the one script'
    assert_equal "#{VOL1}\\#{VM_NAME}", vm.path,
                 'the machine the create answers carries its own folder as its path — the ' \
                 'placement the old flow re-asserted after the host answer erases it, the ' \
                 'compound never loses'
  end

  # ---- 3. stand-alone semantics ride unchanged ----

  def test_a_standalone_create_names_no_placement_and_keeps_the_host_default
    fog = PlacementFog.new
    cr, = build_cr(fog: fog)

    vm = cr.create_vm(name: 'placement-standalone', start: '0', generation: 2,
                      memory_startup: '512', processor_count: '1',
                      dynamic_memory_enabled: '0', notes: 'placement')

    assert_equal 'C:\VMs', fog.compound_calls.first[:path],
                 'the stand-alone config fallback rides exactly as the contract left it'
    assert_equal "C:\\VMs\\placement-standalone", vm.path,
                 'the stand-alone machine’s folder hangs off the host default, named by no placement'
  end

  # ---- 2. the plugin shim answers nothing for placement ----

  def test_the_plugin_shim_no_longer_answers_placement_itself
    shim = FogExtensions::Hyperv::Server
    %i[placement_path placement_path= build_vhd_path].each do |answered|
      assert_not_includes shim.instance_methods(false), answered,
                          "the prepended shim must not answer #{answered}: the contract made fog the one " \
                          'place that composes and refuses a disk folder'
    end
  end

  def test_the_prepended_server_carries_fogs_own_disk_path_join
    fog_class = Fog::Hyperv::Compute::Server
    assert_includes fog_class.attributes, :placement_path,
                    'the deployed fog declares placement_path  — the pin this retirement stands on'
    assert_equal Fog::Hyperv::Compute::ServerPaths, fog_class.instance_method(:build_vhd_path).owner,
                 'a prepended server must run fog own refused join — in the paths module the model ' \
                 'split gave it home to — not a plugin override'
  end

  # ---- 4. the WinRM waits are said on every composed client ----

  def test_the_resource_client_sets_the_winrm_waits_fog_only_sends_when_configured
    # built WITHOUT the usual :client stub — this test IS about what the
    # real client hands to Fog::Compute.new
    cr = ForemanHyperv::Hyperv.new(name: 'test-cr', url: CR_URL, user: 'u', password: 'p')
    Fog::Compute.expects(:new).once.with do |options|
      options[:hyperv_endpoint] == CR_URL &&
        options[:hyperv_operation_timeout] == 90 &&
        options[:hyperv_receive_timeout] == 120
    end.returns(Object.new)

    cr.send(:client)
  end

  def test_the_per_node_client_sets_the_same_waits
    cr = ForemanHyperv::Hyperv.new(name: 'test-cr', url: CR_URL, user: 'u', password: 'p')
    cr.hyperv_node_overrides = 'node2 = 192.0.2.67'
    Fog::Compute.expects(:new).once.with do |options|
      options[:hyperv_endpoint] == 'http://192.0.2.67:5985/wsman' &&
        options[:hyperv_operation_timeout] == 90 &&
        options[:hyperv_receive_timeout] == 120
    end.returns(Object.new)

    cr.send(:client_for_node, 'NODE2')
  end
end
