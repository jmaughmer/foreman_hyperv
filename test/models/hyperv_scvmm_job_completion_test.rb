# frozen_string_literal: true

require 'test_helper'
require 'active_support/test_case'

ENV['RAILS_ENV'] = 'test'
unless defined?(FOREMAN_BOOT)
  FOREMAN_BOOT = [
    File.expand_path('../../config/environment.rb', __dir__),
    File.expand_path('../../../config/environment.rb', __dir__),
    File.expand_path('../../../../config/environment.rb', __dir__)
  ].find { |path| File.exist?(path) }
end
require FOREMAN_BOOT if FOREMAN_BOOT && !(defined?(Rails) && Rails.application)

class ScvmmCompletionFogFake
  attr_accessor :finish_answer
  attr_reader :events

  def initialize(events, row)
    @events = events
    @row = row
    @finish_answer = { vm: { id: HypervScvmmJobCompletionTest::VM_ID }, network_adapters: [], steps: [], completed: true }
    @calls = Hash.new(0)
  end

  def get_scvmm_vm(**_kwargs)
    record(:get_scvmm_vm)
    @row
  end

  def finish_scvmm_vm(**_kwargs)
    record(:finish_scvmm_vm)
    finish_answer
  end

  def start_scvmm_vm(id:, scvmm_id:)
    record(:start_scvmm_vm)
    { id: id, scvmm_id: scvmm_id }
  end

  def call_count(request)
    @calls[request]
  end

  private

  def record(request)
    @calls[request] += 1
    events << request
  end
end

class ScvmmCompletionResourceFake
  attr_reader :client, :events, :marker

  def initialize(client, events)
    @client = client
    @events = events
  end

  def scvmm_finish_read_ready(_scvmm_id)
    events << :read_marker
    marker
  end

  def scvmm_finish_write_ready(_scvmm_id, vm_id:)
    events << :ready
    @marker = { 'state' => 'ready', 'vm_id' => vm_id }
  end

  def scvmm_finish_write_failed(_scvmm_id, error:)
    events << :failed
    @marker = { 'state' => 'failed', 'error' => error }
  end

  def scvmm_host_for_wait(_scvmm_id)
    events << :host_for_wait
    :host
  end

  def scvmm_job_error_details(_job)
    events << :error_details
    'job detail'
  end

  def scvmm_reconcile_host_uuid(_row, **_kwargs)
    events << :uuid
    :host
  end

  def scvmm_finish_payload(row, scvmm_id, interfaces, settings)
    events << :payload
    { id: row[:id] || scvmm_id, scvmm_id: scvmm_id, network_adapters: interfaces, settings: settings }
  end

  def scvmm_remember_ids(_rows)
    events << :ids
  end

  def scvmm_refuse_incomplete_finish!(scvmm_id, result)
    events << :check
    return if result[:completed]

    scvmm_finish_write_failed(scvmm_id, error: 'incomplete')
    raise Foreman::Exception, 'finish incomplete'
  end

  def scvmm_reconcile_host_nics(_host, _result)
    events << :nics
  end
end

class HypervScvmmJobCompletionTest < ActiveSupport::TestCase
  SCVMM_ID = '0f9e8d7c-6b5a-4938-2c1b-0a9f8e7d6c5b'
  VM_ID = '9a8b7c6d-5e4f-4031-8273-6c5b4a9d8e7f'

  def setup
    return if FOREMAN_BOOT || (defined?(Rails) && Rails.application)

    skip 'Needs a booted Foreman (rake test:plugins): these cover SCVMM completion.'
  end

  def build_completion(finish_answer: nil)
    events = []
    row = { id: VM_ID, scvmm_id: SCVMM_ID, name: 'vm-1.example.com' }
    fog = ScvmmCompletionFogFake.new(events, row)
    fog.finish_answer = finish_answer if finish_answer
    resource = ScvmmCompletionResourceFake.new(fog, events)
    [ForemanHyperv::ScvmmJobCompletion.new(resource), fog, resource, events]
  end

  def finish(completion, start_after: true)
    completion.finish(
      SCVMM_ID, start_after: start_after, interfaces: [], host_expected: false, vm_name: 'vm-1.example.com'
    )
  end

  def test_finish_orders_uuid_grants_nics_power_and_the_ready_marker
    completion, _fog, _resource, events = build_completion

    assert_equal VM_ID, finish(completion)

    assert_equal %i[read_marker get_scvmm_vm uuid payload finish_scvmm_vm ids check nics
                    start_scvmm_vm ready], events
  end

  def test_a_ready_marker_makes_retry_idempotent
    completion, fog, resource, events = build_completion

    assert_equal VM_ID, finish(completion)
    assert_equal VM_ID, finish(completion)

    assert_equal 1, fog.call_count(:get_scvmm_vm)
    assert_equal 1, fog.call_count(:finish_scvmm_vm)
    assert_equal 1, fog.call_count(:start_scvmm_vm)
    assert_equal 1, events.count(:ready)
    assert_equal :read_marker, events.last
    assert_equal 'ready', resource.marker['state']
  end

  def test_an_incomplete_finish_retries_without_powering_on_early
    incomplete = { vm: { id: VM_ID }, network_adapters: [], steps: [], completed: false }
    completion, fog, resource, _events = build_completion(finish_answer: incomplete)

    assert_raises(Foreman::Exception) { finish(completion) }
    assert_equal 0, fog.call_count(:start_scvmm_vm)
    assert_equal 'failed', resource.marker['state']

    fog.finish_answer = { vm: { id: VM_ID }, network_adapters: [], steps: [], completed: true }
    assert_equal VM_ID, finish(completion)
    assert_equal 1, fog.call_count(:start_scvmm_vm)
    assert_equal 'ready', resource.marker['state']
  end

  def test_terminal_failure_marks_the_completion_without_finishing_or_powering
    completion, fog, resource, = build_completion

    completion.fail(SCVMM_ID, error: 'The operation was canceled')

    assert_equal 'failed', resource.marker['state']
    assert_equal 0, fog.call_count(:finish_scvmm_vm)
    assert_equal 0, fog.call_count(:start_scvmm_vm)
  end

  def test_host_and_error_adapters_keep_their_public_boundary
    completion, _fog, _resource, events = build_completion

    assert_equal :host, completion.host_for_wait(SCVMM_ID)
    assert_equal 'job detail', completion.error_details({})
    assert_equal %i[host_for_wait error_details], events
  end
end
