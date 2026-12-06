# frozen_string_literal: true

require 'test_helper'
require 'active_support/test_case'
require 'logger'

# The Host::Managed-side compute-update contract, pinned on a plain double:
# core's orchestration acts on exactly the return values these methods
# answer, so a falsy super must propagate and a raising interface sync must
# answer false — the old code filed the failure and then answered true, and
# orchestration committed the next task on an update that never finished.
#
# The concern is PREPENDED onto the double, exactly as the engine prepends
# it onto Host::Managed: `super` inside the concern reaches the double's own
# methods, and the test sets what core would answer.
class HypervHostComputeUpdateTest < ActiveSupport::TestCase
  class FakeComputeResource
    def to_s
      'lab-cr'
    end
  end

  class FakeHost
    prepend ForemanHyperv::HostManagedExtensions

    attr_accessor :provider, :compute_resource, :name, :sync_error
    attr_reader :failures, :updated
    attr_writer :super_answer

    def initialize
      @failures = []
      @super_answer = true
    end

    # Core's setComputeUpdate stand-in: the answer the double is set to.
    # rubocop:disable-next Naming/MethodName
    def setComputeUpdate
      @super_answer
    end

    # Core's failure recorder: it answers false, and that false is a
    # contract — orchestration rolls back on it.
    def failure(message, _exception = nil)
      @failures << message
      false
    end

    # ActiveRecord's update stand-in: records what super would receive.
    def update(attributes = {})
      @updated = attributes
      true
    end

    # The concern's sync reads the interfaces; an empty list answers before
    # any further read, and a raised error is the failure the contract pins.
    def interfaces
      raise @sync_error if @sync_error

      []
    end

    def logger
      @logger ||= Logger.new(File::NULL)
    end

    # The concern's failure message is localized; the double answers the
    # msgid unchanged, the way an untranslated catalog would.
    def _(text)
      text
    end
  end

  def build_host(provider: 'Hyper-V', super_answer: true)
    host = FakeHost.new
    host.provider = provider
    host.compute_resource = FakeComputeResource.new
    host.name = 'web01.example.com'
    host.super_answer = super_answer
    host
  end

  # ---- setComputeUpdate: the return value IS the contract ----------------------

  def test_a_falsy_super_propagates_and_the_sync_never_runs
    host = build_host(super_answer: false)
    # A sync that would raise if it ran: a recorded failure proves it ran.
    host.sync_error = ArgumentError.new('the sync must not run')

    assert_equal false, host.setComputeUpdate
    assert_empty host.failures,
                 'a failed super is a failed update; syncing interfaces on top of it ' \
                 'and answering true told orchestration to continue'
  end

  def test_a_raising_sync_answers_false_and_files_the_failure
    host = build_host
    host.sync_error = ArgumentError.new('no matching interface')

    assert_equal false, host.setComputeUpdate
    assert_equal 1, host.failures.size
    assert_includes host.failures.first, 'no matching interface'
  end

  def test_a_hyper_v_host_with_a_good_sync_answers_true
    host = build_host

    assert_equal true, host.setComputeUpdate
    assert_empty host.failures
  end

  def test_other_providers_pass_the_super_answer_through
    host = build_host(provider: 'Libvirt', super_answer: false)
    host.sync_error = ArgumentError.new('the sync must not run')

    assert_equal false, host.setComputeUpdate
    assert_empty host.failures
  end

  # ---- update / hyperv_add_attributes: either key spelling is the submission ---

  def test_update_copies_interface_rows_into_the_compute_side_under_either_key
    ['compute_attributes', :compute_attributes].each do |outer_key|
      host = build_host
      attributes = { outer_key => {},
                     'interfaces_attributes' => { '0' => { 'switch_name' => 'vSwitch0' } } }

      host.update(attributes)

      compute = attributes[outer_key]
      assert_equal({ '0' => { 'switch_name' => 'vSwitch0' } }, compute['interfaces_attributes'],
                   "#{outer_key.inspect}: the compute side must see the rows the form posted")
    end
  end

  def test_update_without_interface_rows_leaves_the_payload_alone
    host = build_host
    attributes = { 'compute_attributes' => { 'memory_startup' => 1 } }

    host.update(attributes)

    assert_equal({ 'memory_startup' => 1 }, attributes['compute_attributes'])
  end

  def test_other_providers_skip_the_copy_entirely
    host = build_host(provider: 'Libvirt')
    attributes = { 'compute_attributes' => { 'memory_startup' => 1 },
                   'interfaces_attributes' => { '0' => { 'switch_name' => 'vSwitch0' } } }

    host.update(attributes)

    assert_equal({ 'memory_startup' => 1 }, attributes['compute_attributes'],
                 "the copy is the plugin's; other providers' payloads stay theirs")
  end
end
