# frozen_string_literal: true

require 'test_helper'
require 'active_support/test_case'

# Model-level refusals: the seven sites, the URL VM id, the edit path, and the
# promise that no fog call ever carries the user's string. These need a booted
# Foreman (compute resources are Active Record), so the file looks for the app
# around the plugin — the Foreman tree's rake test:plugins task, or a
# development install — and says so out loud where none exists, rather than
# pretending the tests ran.
ENV['RAILS_ENV'] = 'test'
FOREMAN_BOOT = [
  File.expand_path('../../config/environment.rb', __dir__),
  File.expand_path('../../../config/environment.rb', __dir__),
  File.expand_path('../../../../config/environment.rb', __dir__)
].find { |path| File.exist?(path) }
require FOREMAN_BOOT if FOREMAN_BOOT && !(defined?(Rails) && Rails.application)

if FOREMAN_BOOT || (defined?(Rails) && Rails.application)
  # The device constructors below build the real fog model classes. fog only
  # requires them when a real compute driver is instantiated — which these
  # refusal tests deliberately never do — so load exactly these models.
  require 'fog/hyperv'
  require 'fog/hyperv/compute/models/network_adapter'
  require 'fog/hyperv/compute/models/vhd'
  require 'fog/hyperv/compute/models/hard_drive'
  require 'fog/hyperv/compute/models/dvd_drive'
  require 'fog/hyperv/compute/models/server'
end

# ActiveSupport::TestCase (not bare Minitest) so the assert_not_* family the
# Foreman style demands actually resolves; mocha's API lands on subclasses
# the same way it did on the plain one.
class HypervRefusalsTest < ActiveSupport::TestCase
  VALID_GUID = '94f8b7b0-2a1d-4a1d-9f2e-6c0f1d2e3a4b'
  OTHER_GUID = '11b62f52-3c60-4b8e-a5d1-8f2b7c9d0e41'

  # Records every fog call and the arguments that came with it, and answers
  # every chained method with itself: a legitimate string appearing anywhere in
  # the recording means the promise was broken.
  class FogSpy
    attr_reader :calls

    def initialize(calls = [])
      @calls = calls
    end

    def method_missing(name, *args)
      @calls << [name, args]
      FogSpy.new(@calls)
    end

    def respond_to_missing?(_name, _include_private = false)
      true
    end

    def strings
      @calls.flat_map { |(_name, args)| scan(args) }
    end

    private

    def scan(value)
      case value
      when Hash then value.flat_map { |k, v| [k.to_s] + scan(v) }
      when Array then value.flat_map { |v| scan(v) }
      else [value.to_s]
      end
    end
  end

  def setup
    unless FOREMAN_BOOT || (defined?(Rails) && Rails.application)
      skip 'Needs a booted Foreman (rake test:plugins): these cover model-level refusals.'
    end
    begin
      require 'mocha/minitest'
    rescue LoadError
      skip 'mocha is not available outside the Foreman bundle.'
    end
    # a stand-alone fake answers the cluster gate no, and the gate
    # now re-asks once across a pause — the pause is stubbed suite-wide here
    # so the flap doctrine is exercised without the suite clock running it.
    ForemanHyperv::Hyperv.any_instance.stubs(:flap_pause)

    @fog = FogSpy.new
    @cr = ForemanHyperv::Hyperv.new(
      name: 'test-cr', url: 'http://node1.example.com:5985/wsman', user: 'u', password: 'p'
    )
    @cr.stubs(:client).returns(@fog)
    @cr.stubs(:hypervisor).returns(stub('hypervisor', name: 'node1.example.com'))
    @cr.stubs(:endpoint_cluster).returns(nil)
    @cr.stubs(:clusters).returns([])
  end

  def node_url(cr, node)
    cr.node_routing.resolve(node, order: %i[override discovery]).endpoint
  end

  def discovered(cr, node)
    cr.node_routing.resolve(node, order: %i[discovery]).identity_host
  end

  # --- the URL VM id, a view-permission surface -------------------------------

  def test_find_vm_by_uuid_refuses_before_super
    assert_raises(ForemanHyperv::UnsafeIdentifier) { @cr.find_vm_by_uuid("x';whoami;'") }
    assert_raises(ForemanHyperv::UnsafeIdentifier) { @cr.find_vm_by_uuid('some-vm-name') }
    assert_empty @fog.calls
  end

  def test_find_vm_by_uuid_refuses_a_guid_with_a_trailing_payload
    assert_raises(ForemanHyperv::UnsafeIdentifier) { @cr.find_vm_by_uuid("#{VALID_GUID}\n';whoami;'") }
    assert_empty @fog.calls
  end

  def test_vm_from_cluster_owner_raises_instead_of_answering_nil
    assert_raises(ForemanHyperv::UnsafeIdentifier) { @cr.send(:vm_from_cluster_owner, "x';whoami;'") }
    assert_empty @fog.calls
  end

  # --- the refused operations --------------------------------------------------

  def test_destroy_refuses_a_hostile_id_rather_than_reporting_success
    # The old flow turned NotFound into a successful delete; a refusal must
    # raise, or core drops the host record and the machine goes on running.
    assert_raises(ForemanHyperv::UnsafeIdentifier) { @cr.destroy_vm("x';whoami;'") }
    assert_empty @fog.calls
  end

  def test_new_vm_passes_a_broken_connection_through_as_nil
    # With a dead WinRM endpoint, core's new_vm returns nil (its
    # errors-guard) and our NIC assignment ran onto the nil — the host create
    # died with a NoMethodError 500 instead of core's own connection error.
    # nil must ride through untouched; the caller tolerates it.
    @cr.stubs(:test_connection)
    @cr.errors.add(:base, 'WinRM endpoint refused the handshake')
    # FogSpy answers every chained call with itself, so if servers.new ran,
    # the result would not be nil: assert_nil is the proof the guard held.
    assert_nil @cr.new_vm(name: 'vm')
  end

  def test_a_quote_in_a_machine_name_reaches_fog_which_quotes_it
    # Quoting is the wire boundary's job now: the name is honest form
    # traffic, so it rides to fog instead of dying in the validator.
    @cr.new_vm(name: "vm';whoami;'")
    assert_not_empty @fog.calls
  end

  # --- the edit path and the device hashes --------------------------------------

  def test_edit_refuses_a_forged_interface_placement_and_a_forged_volume_id
    assert_raises(ForemanHyperv::UnsafeIdentifier) do
      @cr.save_vm(VALID_GUID, interfaces_attributes: { '0' => { computer_name: 'x$(whoami)' } })
    end
    assert_raises(ForemanHyperv::UnsafeIdentifier) do
      @cr.save_vm(VALID_GUID, volumes_attributes: { '0' => { id: "a'b" } })
    end
    assert_empty @fog.calls
  end

  def test_new_device_hashes_are_validated
    # What the gate still refuses is structure: a key send() would dispatch
    # off-list, and a device id outside the shapes the endpoint reports.
    assert_raises(ForemanHyperv::UnsafeIdentifier) { @cr.new_interface(computer_name: "a'b") }
    assert_raises(ForemanHyperv::UnsafeIdentifier) { @cr.new_volume(id: "a'b") }
    assert_empty @fog.calls

    # Text with quotes is fog's to quote at the wire: the honest shapes reach
    # the models unmangled. The disk one runs through the real fog model
    # classes (loaded at the top of this file), so the vhd its constructor
    # demands is a real Vhd, handed out by a stubbed collection.
    vhd = Fog::Hyperv::Compute::Vhd.new(basename: 'Disk 1', size: 1024)
    vhds = stub('vhds')
    vhds.stubs(:new).returns(vhd)
    # The backtick name must reach fog's collection exactly as typed — pinned
    # as its own expectation; the honest names ride the plain stub above.
    vhds.expects(:new).with { |attrs| attrs[:basename] == 'x`whoami`' }.at_least(1).returns(vhd)
    @fog.stubs(:vhds).returns(vhds)
    assert_equal "a'b", @cr.new_interface(name: "a'b").name
    @cr.new_volume(basename: 'x`whoami`', size: 1024)

    # Legitimate hashes are not collateral damage either.
    @cr.new_interface(name: 'Network Adapter', switch_name: 'Default Switch')
    @cr.new_volume(basename: 'Disk 1', size: 1024)
  end

  # --- placement membership ------------------------------------------------------

  def test_cluster_name_must_be_a_member_never_asked_of_the_host
    # Not a character question any more: a quoted string is simply not a
    # member of what the endpoint reported, and membership refuses it.
    assert_raises(ForemanHyperv::OperationRefused) { @cr.new_vm(cluster_name: "x';whoami;'") }
    assert_raises(ForemanHyperv::OperationRefused) { @cr.new_vm(cluster_name: 'HVCLUSTER') } # listing read empty
    assert_empty @fog.calls
  end

  def test_computer_name_must_be_a_name_the_host_reported
    assert_raises(ForemanHyperv::OperationRefused) { @cr.new_vm(computer_name: 'evil.example.com') }
    assert_empty @fog.calls
  end

  def test_a_membership_read_that_will_not_answer_refuses
    # Not a PSError instance: fog's PSError takes a parsed command output, and
    # what matters to the placement gate is only that a membership read failed.
    @cr.stubs(:hypervisor).raises(Fog::Errors::Error, 'membership read did not answer')
    assert_raises(ForemanHyperv::OperationRefused) { @cr.new_vm(computer_name: 'node1.example.com') }
    assert_empty @fog.calls
  end

  def test_placement_names_are_read_unfiltered_and_matched_case_insensitively
    @cr.stubs(:endpoint_cluster).returns(stub('cluster', nodes: [stub('node', name: 'NODE2')]))

    names = @cr.send(:placement_target_names)
    assert_includes names, 'node2'
    assert_includes names, 'node1.example.com' # endpoint host from the URL and Get-VMHost
    # No fog call carried a user string, because none was involved: the reads
    # are the unfiltered Get-VMHost and Get-ClusterNode paths.
    @fog.strings.each { |s| assert_not_includes s, '$(' }
  end

  # --- the refusal message read: a % in a value must not crash it ----------------
  # Foreman::Exception#message runs `_(message) % params`, so a refusal built
  # from a pre-formatted string crashes when the interpolated value carries a
  # literal % ("Uplink 100%", a URL with %20). The converted shape — template
  # plus sanitized params — renders the value (sans %) instead.

  def test_a_percent_in_an_owner_name_renders_the_refusal_instead_of_crashing
    vm = stub('vm', id: VALID_GUID)

    error = assert_raises(ForemanHyperv::OperationRefused) do
      @cr.set_cluster_vm_preferred_owners(vm, ['100%', '100%'])
    end
    message = error.message
    assert_includes message, '100', 'the refused name rides the message in sanitized form'
    assert_includes message, 'more than once'
  end

  def test_a_percent_in_an_unknown_owner_name_renders_the_refusal_instead_of_crashing
    vm = stub('vm', id: VALID_GUID)
    @cr.stubs(:cluster_node_names).returns(['node1'])

    error = assert_raises(ForemanHyperv::OperationRefused) do
      @cr.set_cluster_vm_preferred_owners(vm, ['100%'])
    end
    message = error.message
    assert_includes message, 'no node named 100', 'the unknown name rides the message in sanitized form'
  end

  def test_a_percent_in_a_discovered_address_renders_the_refusal_instead_of_crashing
    cr = ForemanHyperv::Hyperv.new(name: 'test-cr', url: 'http://hv.example:5985/wsman', user: 'u', password: 'p')
    rows = {
      'node2' => [['100%a', '100%b'], true],
      'node3' => [['fe80::100%'], true]
    }
    cr.stubs(:cached_node_addresses).returns(rows)

    ambiguous = assert_raises(ForemanHyperv::OperationRefused) { discovered(cr, 'node2') }
    assert_includes ambiguous.message, '100a, 100b', 'both candidates ride the refusal in sanitized form'

    not_ipv4 = assert_raises(ForemanHyperv::OperationRefused) { discovered(cr, 'node3') }
    assert_includes not_ipv4.message, 'fe80::100', 'the undialable address rides the refusal in sanitized form'
  end

  def test_a_percent_in_a_composed_node_endpoint_renders_the_refusal_instead_of_crashing
    cr = ForemanHyperv::Hyperv.new(name: 'test-cr', url: 'https://hv.example:5985/wsman', user: 'u', password: 'p')
    cr.stubs(:hyperv_node_overrides).returns('node1 = 100%.example.com:6000')
    cr.stubs(:hyperv_ca_trust_path).returns(nil)

    error = assert_raises(ForemanHyperv::OperationRefused) { node_url(cr, 'node1') }
    message = error.message
    assert_includes message, '100.example.com:6000', 'the composed endpoint rides the refusal in sanitized form'
    assert_includes message, 'certificate'
  end

  # --- the public cluster accessor ------------------------------------------

  def test_public_cluster_lookup_never_asks_the_host_about_the_name
    cluster = stub('cluster', name: 'HVCLUSTER', id: 'cid')
    @cr.stubs(:clusters).returns([cluster])

    assert_equal cluster, @cr.send(:cluster_named, 'HVCLUSTER')
    assert_nil @cr.send(:cluster_named, "x';whoami;'")
    assert_nil @cr.send(:cluster_named, 'NotARealCluster')
    assert_nil @cr.send(:cluster_named, nil)
    assert_empty @fog.calls
  end

  # --- fog_extensions cluster_name= (assignment-time sink) -------------------------

  def test_cluster_name_assignment_stores_the_name_and_asks_the_host_nothing
    service = FogSpy.new(@fog.calls)
    fog_server = Fog::Hyperv::Compute::Server.new(service: service)

    fog_server.cluster_name = 'hvcluster'
    assert_equal 'hvcluster', fog_server.cluster_name
    fog_server.cluster_name = ''
    assert_nil fog_server.cluster_name
    fog_server.cluster_name = 'HVCLUSTER'
    assert_equal 'HVCLUSTER', fog_server.cluster_name

    # The writer reads nothing at all: membership is the compute resource's
    # own gate — validate_placement! refuses a cluster the cached listing
    # does not name, pinned through new_vm above — so a mass-assign never
    # costs a live cluster listing, and no user string reaches the wire.
    @fog.strings.each { |s| assert_not_includes s, 'whoami' }
    assert_empty @fog.calls
  end

  # --- the connection proof on the render path (WAN budget) --------------------

  class ConnectionHostSpy
    attr_reader :first_calls

    def initialize
      @first_calls = 0
    end

    def hosts
      self
    end

    def first
      @first_calls += 1
      Struct.new(:attributes).new({ name: 'NODE1' })
    end
  end

  def render_path_cr(password: 'p')
    resource = ForemanHyperv::Hyperv.new(name: 'test-cr', url: 'http://node1.example.com:5985/wsman',
                                         user: 'u', password: password)
    # Foreman's ComputeResourceCache only caches for a persisted resource with
    # caching enabled (cache_enabled? asks both) — the form always renders a
    # saved row, so the cache tests stand in one too.
    resource.stubs(:persisted?).returns(true)
    resource.stubs(:caching_enabled).returns(true)
    resource
  end

  # core's new_vm runs test_connection on EVERY machine-form render; a cold
  # Get-VMHost shell there alone outran the 60 s proxy budget on the WAN link.
  # The proof rides the cached hypervisor read.
  def test_the_connection_proof_rides_the_cached_hypervisor_read
    previous = Rails.cache
    Rails.cache = ActiveSupport::Cache::MemoryStore.new
    spy = ConnectionHostSpy.new
    cr = render_path_cr
    cr.stubs(:client).returns(spy)

    assert_nil cr.connection_error
    assert_nil cr.connection_error
    assert_equal 1, spy.first_calls, 'a second render rides the cached proof, not a fresh shell'
  ensure
    Rails.cache = previous
  end

  # Credentials are part of the proof: an edit that moves a password must
  # never be served yesterday's success.
  def test_a_credential_edit_rereads_the_connection_proof
    previous = Rails.cache
    Rails.cache = ActiveSupport::Cache::MemoryStore.new
    spy = ConnectionHostSpy.new
    cr = render_path_cr
    cr.stubs(:client).returns(spy)
    assert_nil cr.connection_error

    cr.password = 'moved-secret'
    assert_nil cr.connection_error
    assert_equal 2, spy.first_calls, 'a moved password re-asks instead of riding the old proof'
  ensure
    Rails.cache = previous
  end

  # An endpoint that answers but names no Hyper-V host is an honest refusal,
  # not a crash on nil.
  def test_an_endpoint_without_a_hyper_v_report_refuses_by_name
    previous = Rails.cache
    Rails.cache = ActiveSupport::Cache::MemoryStore.new
    empty = Class.new do
      def hosts
        self
      end

      def first
        nil
      end
    end.new
    cr = render_path_cr
    cr.stubs(:client).returns(empty)

    error = cr.connection_error
    assert_includes error, 'did not return a Hyper-V host'
  ensure
    Rails.cache = previous
  end
end
