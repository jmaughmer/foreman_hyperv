# frozen_string_literal: true

require 'test_helper'
require 'active_support/test_case'
require_relative '../support/contract_helper'
require_relative '../support/winrm_budget_helper'
require_relative '../support/recording_client'
require_relative '../support/scvmm_lifecycle_double'

# S11 + S13 wired up. The two support helpers documented a contract and a
# budget discipline that no test loaded or called — dead letters are how the
# query-seam drift and the uncached CSV reads shipped. This file
# loads both and calls both: verify_fog_double! pins the double against the
# REAL Fog::Hyperv::Compute::Real (either side renaming or privatizing a seam
# goes red here), and a budget test pins the cluster listing against a
# constant number of logical shells through the actual clusters() code path.
class RecordingClientContractTest < ActiveSupport::TestCase
  include ContractHelper
  include WinRmBudgetHelper

  # The fog cluster model as the plugin consumes it: id/name for the list and
  # the shared_volumes read (same shape as the available-storage-domains
  # suite's ClusterDouble).
  ClusterModel = Struct.new(:id, :name, :volumes, keyword_init: true) do
    def attributes
      { id: id, name: name }
    end

    def shared_volumes
      volumes
    end
  end

  # Canonical model doubles written from fog's live signatures; the full
  # parameter list (names, kinds, defaults' presence) is compared, so a
  # renamed keyword or a moved positional goes red even when the name holds.
  class CanonicalServerDouble
    def start; end

    def stop(turn_off: false); end

    def destroy(underlying: false); end

    # destroy's entry point on the pinned fog floor; keyword-only like destroy.
    def teardown(delete_vhd_paths: [], underlying: false, remove_cluster_role: false); end
  end

  class CanonicalHardDriveDouble
    def destroy(underlying: false); end
  end

  # Written from fog's live transport signatures; the equality below is the
  # pin — a fog-side rename or moved positional turns it red.
  class CanonicalTransportDouble
    def run_cmd(cmd, _skip_json: false, _target_computer: nil, _operation_timeout: nil, _retryable: nil, **options); end

    def run_wql(query, _namespace: 'root/virtualization/v2', **where); end
  end

  def build_cr(double)
    cr = ForemanHyperv::Hyperv.new(name: 'test-cr', url: 'http://hyperv.example.com:5985/wsman',
                                   user: 'u', password: 'p')
    cr.stubs(:client).returns(double)
    cr.stubs(:cluster_endpoint?).returns(true)
    # Unsaved resource: core's ComputeResourceCache would key off a persisted
    # id, so the test names the pass-through explicitly rather than leaning
    # on whatever store the booted app happens to carry.
    cr.stubs(:cache).returns(TestSupport::PassthroughCache.new)
    cr
  end

  # ---- S11: the double and the contract are one thing ---------------------

  def test_the_double_covers_every_public_fog_seam_the_plugin_consumes
    verify_fog_double!(TestSupport::RecordingFogDouble.new)
  end

  def test_the_scvmm_double_refuses_what_the_real_request_refuses
    double = TestSupport::ScvmmLifecycleFogDouble.new(set_scvmm_vm: {})

    double.set_scvmm_vm(id: 'vm-1', cpu_count: 2)
    unknown = assert_raises(Minitest::Assertion) { double.set_scvmm_vm(id: 'vm-1', processor_count: 2) }
    missing = assert_raises(Minitest::Assertion) { double.set_scvmm_vm(cpu_count: 2) }
    unscripted = assert_raises(Minitest::Assertion) { double.start_scvmm_vm(id: 'vm-1') }

    assert_includes unknown.message, 'processor_count'
    assert_includes missing.message, 'missing [:id]'
    assert_includes unscripted.message, 'did not script an answer for start_scvmm_vm'
  end

  # ---- C1: the destroy seam is keyword-only --------------------------------

  # Fog's Server#destroy takes the folder/file flag as the :underlying KEYWORD.
  # A positional call used to sail into that method and be swallowed by its
  # default (or the reverse drift after a fog change), silently un-deleting —
  # or deleting — the very file the caller decided on. Pinning the parameter
  # shape here turns any positional/keyword drift between the plugin's call
  # sites and fog into a red test rather than a wrong destroy.
  def test_the_server_model_destroy_takes_underlying_as_a_keyword
    params = Fog::Hyperv::Compute::Server.instance_method(:destroy).parameters

    assert_includes params, %i[key underlying],
                    'the plugin calls vm.destroy(underlying: …); fog must answer that keyword'
    positional = params.select { |(kind, _name)| %i[req opt rest].include?(kind) }
    assert_empty positional,
                 'a positional parameter would re-open the silent positional/keyword drift this pins'
  end

  # ---- R6: parameter shapes, not just names --------------------------------

  def test_the_server_model_seams_match_the_canonical_double_signatures
    verify_signature!(Fog::Hyperv::Compute::Server, CanonicalServerDouble,
                      :start, :stop, :destroy, :teardown)
  end

  # The disk seam took the same keyword-only shape as Server#destroy; a
  # double that quietly widened it to positional re-opens the same drift.
  def test_the_hard_drive_model_destroy_matches_the_canonical_double_signature
    verify_signature!(Fog::Hyperv::Compute::HardDrive, CanonicalHardDriveDouble, :destroy)

    params = Fog::Hyperv::Compute::HardDrive.instance_method(:destroy).parameters
    assert_includes params, %i[key underlying]
    positional = params.select { |(kind, _name)| %i[req opt rest].include?(kind) }
    assert_empty positional, 'HardDrive#destroy must stay keyword-only like Server#destroy'
  end

  # The recording double shadows Real, so its transport seams must answer
  # Real's exact parameter list. It collects into **options, which swallows
  # renamed keywords (the plugin passes _skip_json: and _namespace: straight
  # through), so pin it against a canonical double instead and let the
  # canonical double carry the documented shape.
  def test_the_recording_double_cannot_swallow_renamed_transport_keywords
    verify_signature!(Fog::Hyperv::Compute::Real, CanonicalTransportDouble,
                      :run_cmd, :run_wql)
  end

  # The recording double must still accept every argument the plugin sends
  # today: positional script plus Real's underscored keywords. If Real's
  # shape above drifts, this fails alongside it.
  def test_the_recording_double_answers_every_transport_call_the_plugin_makes
    double = TestSupport::RecordingFogDouble.new

    double.run_cmd('Get-Something', _skip_json: true)
    double.run_wql('SELECT * FROM Msvm_ComputerSystem', _namespace: 'root/cimv2')

    assert_equal :run_cmd, double.recorded_shells.first[0]
    assert_equal 'Get-Something', double.recorded_shells.first[1]
    assert_equal 'SELECT * FROM Msvm_ComputerSystem', double.recorded_wql.first[0]
    assert_equal({ _skip_json: true }, double.recorded_shells.first.last)
    assert_equal({ _namespace: 'root/cimv2' }, double.recorded_wql.first.last)
  end

  # ---- S13: the listing cost is a pinned constant --------------------------

  # One cluster listing is two client calls at this seam — the read inside
  # _clusters and the model reload on the cached attributes — NO matter how
  # many clusters or volumes the endpoint answers. The N+1 class this pins
  # (destroy_vm read Get-ClusterSharedVolume 2x per disk) is exactly a count
  # that grows with the payload; it can no longer ship green.
  def test_a_cluster_listing_costs_two_client_calls_whatever_it_answers
    volumes = [ClusterModel.new(id: 'v1', name: 'Volume1', volumes: []),
               ClusterModel.new(id: 'v2', name: 'Volume2', volumes: [])]
    machine = ClusterModel.new(id: 'f5fc878c-0000-0000-0000-000000000000',
                               name: 'mock-cluster', volumes: volumes)
    collection = TestSupport::FogCollection.new([machine])
    double = TestSupport::RecordingFogDouble.new(clusters: collection)
    cr = build_cr(double)

    clusters = assert_max_winrm_calls(double, max_shells: 2) { cr.clusters }

    assert_equal ['mock-cluster'], clusters.map(&:name)
    assert_equal %i[clusters clusters], double.recorded_shells.map(&:first),
                 'one read plus one model load; anything per-cluster is the fan-out this pins'
    assert_equal [{ id: 'f5fc878c-0000-0000-0000-000000000000', name: 'mock-cluster' }], collection.loaded,
                 'the reload rode the attributes the cache block serialized'
  end

  # The transport seams split ledgers the way the helper counts them: a WQL
  # read is not a shell.
  def test_wql_rides_its_own_ledger_on_the_double_too
    double = TestSupport::RecordingFogDouble.new

    assert_max_winrm_calls(double, max_shells: 0, max_wql: 1) do
      double.run_wql('SELECT * FROM Msvm_ComputerSystem')
    end

    assert_empty double.recorded_shells
    assert_equal 1, double.recorded_wql.size
  end
end
