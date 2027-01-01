# frozen_string_literal: true

require 'test_helper'
require 'active_support/test_case'
require 'active_support/cache'
require 'timeout'

ENV['RAILS_ENV'] = 'test'
unless defined?(FOREMAN_BOOT)
  FOREMAN_BOOT = [
    File.expand_path('../../config/environment.rb', __dir__),
    File.expand_path('../../../config/environment.rb', __dir__),
    File.expand_path('../../../../config/environment.rb', __dir__)
  ].find { |path| File.exist?(path) }
end
require FOREMAN_BOOT if FOREMAN_BOOT && !(defined?(Rails) && Rails.application)

class ScvmmCompletionCacheFake
  attr_reader :events
  attr_accessor :before_write, :after_write, :before_lock, :before_marker_write, :atomic_release,
                :failed_terminal_state, :failed_write_state, :before_lock_read, :before_delete, :after_delete,
                :after_read

  def initialize(events)
    @events = events
    @values = {}
    @expires_at = {}
    @mutex = Mutex.new
    @atomic_release = true
  end

  # Foreman's own test teardown clears Rails.cache, which is this store here.
  def clear(*)
    @mutex.synchronize do
      @values.clear
      @expires_at.clear
    end
  end

  def read(key)
    value = @mutex.synchronize do
      expire_key(key)
      @values[key]
    end
    events << :read_marker unless key.end_with?('/lock', '/revision')
    before_lock_read&.call(key) if key.end_with?('/lock')
    after_read&.call(key)
    value
  end

  def write(key, value, expires_in: nil, unless_exist: false, **_opts)
    before_lock&.call(key, value) if key.end_with?('/lock')
    before_write&.call(key, value)
    before_marker_write&.call(key, value) if value.is_a?(Hash) && value['state']
    return false if value.is_a?(Hash) && value['state'] == failed_terminal_state
    return false if value.is_a?(Hash) && value['state'] == failed_write_state

    written = @mutex.synchronize do
      expire_key(key)
      next false if unless_exist && @values.key?(key)

      @values[key] = value
      if expires_in
        @expires_at[key] = Process.clock_gettime(Process::CLOCK_MONOTONIC) + expires_in
      else
        @expires_at.delete(key)
      end
      true
    end
    events << value['state'].to_sym if !key.end_with?('/lock', '/revision') && value.is_a?(Hash)
    after_write&.call(key, value)
    written
  end

  def increment(key, amount = 1, **_opts)
    @mutex.synchronize do
      expire_key(key)
      @values[key] = @values.fetch(key, 0).to_i + amount
    end
  end

  def delete(key)
    before_delete&.call(key)
    deleted = false
    @mutex.synchronize do
      deleted = @values.key?(key)
      @values.delete(key)
      @expires_at.delete(key)
      deleted
    end
    after_delete&.call(key)
    deleted
  end

  def compare_and_delete(key, token)
    return false if failed_terminal_state
    return false unless atomic_release

    @mutex.synchronize do
      expire_key(key)
      next false unless @values[key] == token

      @values.delete(key)
      @expires_at.delete(key)
      true
    end
  end

  def expires_at(key)
    @mutex.synchronize { @expires_at[key] }
  end

  def expire(key)
    @mutex.synchronize do
      @values.delete(key)
      @expires_at.delete(key)
    end
  end

  def value
    @mutex.synchronize do
      @values.each_key { |key| expire_key(key) }
      @values.values.find { |value| value.is_a?(Hash) && value['state'] }
    end
  end

  def expire_key(key)
    expires_at = @expires_at[key]
    return unless expires_at && Process.clock_gettime(Process::CLOCK_MONOTONIC) >= expires_at

    @values.delete(key)
    @expires_at.delete(key)
  end
end

class ScvmmCompletionLoggerFake
  def warn(*) end

  def info(*) end
end

class ScvmmCompletionFogFake
  attr_accessor :finish_answer, :job_answer, :start_error, :row_error
  attr_reader :events, :finish_kwargs

  def initialize(events, row)
    @events = events
    @row = row
    @finish_answer = { vm: { id: HypervScvmmJobCompletionTest::VM_ID }, network_adapters: [], steps: [], completed: true }
    @job_answer = { id: 'job-1', status: 'Completed' }
    @calls = Hash.new(0)
  end

  def get_scvmm_vm(**_kwargs)
    record(:get_scvmm_vm)
    raise row_error if row_error

    @row
  end

  def get_scvmm_job(**_kwargs)
    record(:get_scvmm_job)
    answer = job_answer
    answer = answer.shift if answer.is_a?(Array)
    raise answer if answer.is_a?(Exception)

    answer
  end

  def finish_scvmm_vm(**kwargs)
    @finish_kwargs = kwargs
    record(:finish_scvmm_vm)
    raise finish_answer if finish_answer.is_a?(Exception)

    finish_answer
  end

  def start_scvmm_vm(id:, scvmm_id:)
    record(:start_scvmm_vm)
    raise start_error if start_error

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
  attr_reader :client, :events, :avoid_rows

  def initialize(client, events)
    @client = client
    @events = events
  end

  def id
    7
  end

  def name
    'compute-1'
  end

  def logger
    @logger ||= ScvmmCompletionLoggerFake.new
  end

  def bootdisk_ride
    self
  end

  def write_alias(_vm_id, _scvmm_id)
    events << :alias
  end

  def scvmm_remember_ids(_rows)
    events << :ids
  end

  def scvmm_nics
    self
  end

  def create_children(rows)
    rows.map { |row| [{ mac_address_pool: row[:mac_address_pool_id] }, 0] }
  end

  def macs_to_avoid(rows)
    @avoid_rows = rows
    ['00:16:d3:cc:00:02']
  end

  def reconcile(_host, _result)
    events << :nics
  end

  def invalidate_power_window
    events << :power_states_dropped
  end
end

class HypervScvmmJobCompletionTest < ActiveSupport::TestCase
  SCVMM_ID = '0f9e8d7c-6b5a-4938-2c1b-0a9f8e7d6c5b'
  VM_ID = '9a8b7c6d-5e4f-4031-8273-6c5b4a9d8e7f'

  def setup
    return if FOREMAN_BOOT || (defined?(Rails) && Rails.application)

    skip 'Needs a booted Foreman (rake test:plugins): these cover SCVMM completion.'
  end

  UNSET = Object.new.freeze

  def build_completion(finish_answer: nil, job_answer: UNSET, host: nil)
    events = []
    row = { id: VM_ID, scvmm_id: SCVMM_ID, name: 'vm-1.example.com' }
    fog = ScvmmCompletionFogFake.new(events, row)
    fog.finish_answer = finish_answer if finish_answer
    fog.job_answer = job_answer unless job_answer.equal?(UNSET)
    cache = ScvmmCompletionCacheFake.new(events)
    resource = ScvmmCompletionResourceFake.new(fog, events)
    Rails.stubs(:cache).returns(cache)
    host_scope = mock('host scope')
    host_scope.stubs(:first).returns(host)
    Host::Managed.stubs(:where).returns(host_scope)
    host.define_singleton_method(:uuid) { VM_ID } if host && !host.is_a?(Symbol)
    [ForemanHyperv::ScvmmJobCompletion.new(resource), fog, resource, events, cache]
  end

  def finish(completion, start_after: true, interfaces: [], settings: {}, job_id: 'job-1')
    completion.finish(
      SCVMM_ID, start_after: start_after, interfaces: interfaces, host_expected: false,
                vm_name: 'vm-1.example.com', job_id: job_id, settings: settings
    )
  end

  def test_finish_orders_finish_nics_power_and_the_ready_marker
    completion, _fog, _resource, events, = build_completion

    assert_equal VM_ID, finish(completion)

    assert_equal %i[read_marker read_marker get_scvmm_vm finish_scvmm_vm ids nics read_marker read_marker finished
                    read_marker read_marker start_scvmm_vm power_states_dropped read_marker read_marker ready
                    read_marker], events
  end

  def test_a_ready_marker_makes_retry_idempotent
    completion, fog, _resource, events, cache = build_completion

    assert_equal VM_ID, finish(completion)
    assert_equal VM_ID, finish(completion)

    assert_equal 1, fog.call_count(:get_scvmm_vm)
    assert_equal 1, fog.call_count(:finish_scvmm_vm)
    assert_equal 1, fog.call_count(:start_scvmm_vm)
    assert_equal 1, events.count(:ready)
    assert_equal :read_marker, events.last
    assert_equal 'ready', cache.value['state']
  end

  def test_an_incomplete_finish_retries_without_powering_on_early
    incomplete = { vm: { id: VM_ID }, network_adapters: [], steps: [], completed: false }
    completion, fog, _resource, _events, cache = build_completion(finish_answer: incomplete)

    assert_raises(Foreman::Exception) { finish(completion) }
    assert_equal 0, fog.call_count(:start_scvmm_vm)
    assert_equal 'failed', cache.value['state']

    fog.finish_answer = { vm: { id: VM_ID }, network_adapters: [], steps: [], completed: true }
    assert_equal VM_ID, finish(completion)
    assert_equal 1, fog.call_count(:start_scvmm_vm)
    assert_equal 'ready', cache.value['state']
  end

  # The boot disk transfer waits for the marker, so an error without one would keep it waiting.
  def test_every_error_before_the_start_marks_the_finish_as_failed
    { row_error: 'the read dropped', finish_answer: 'the finish dropped' }.each do |step, text|
      completion, fog, _resource, _events, cache = build_completion
      fog.public_send("#{step}=", Fog::Hyperv::Errors::ServiceError.new(text))

      assert_raises(Fog::Hyperv::Errors::ServiceError) { finish(completion) }
      assert_equal 'failed', cache.value['state']
      assert_equal 'job-1', cache.value['job_id']
      assert_includes cache.value['error'], text
      assert_equal 0, fog.call_count(:start_scvmm_vm)
    end

    completion, _fog, resource, _events, cache = build_completion
    resource.stubs(:reconcile).raises(Foreman::Exception, 'the interface did not save')
    assert_raises(Foreman::Exception) { finish(completion) }
    assert_equal 'failed', cache.value['state']
  end

  def test_the_pending_marker_keeps_the_deadline_and_outlives_it
    completion, _fog, _resource, _events, cache = build_completion
    freeze_time do
      deadline = Time.now.to_i + 7200
      completion.write_pending(SCVMM_ID, job_id: 'job-1', deadline_at: deadline)

      marker = cache.value
      assert_equal({ 'state' => 'pending', 'job_id' => 'job-1', 'deadline_at' => deadline },
                   marker.except('write_token', 'generation'))
      assert marker['write_token'].present?
      assert marker['generation'].present?
    end
  end

  def test_the_finish_runs_under_a_pending_marker
    completion, _fog, _resource, _events, cache = build_completion
    deadline = Time.now.to_i + 600
    completion.write_pending(SCVMM_ID, job_id: 'job-1', deadline_at: deadline)

    assert_equal deadline, completion.deadline_at(SCVMM_ID)
    assert_equal VM_ID, finish(completion)
    assert_equal 'ready', cache.value['state']
    assert_nil completion.deadline_at(SCVMM_ID)
  end

  def test_a_failed_marker_write_is_mandatory_in_completion_failures
    completion, fog, = build_completion
    Rails.cache.failed_terminal_state = 'failed'
    fog.row_error = Fog::Hyperv::Errors::ServiceError.new('the read dropped')

    error = assert_raises(Foreman::Exception) { finish(completion) }

    assert_includes error.message, 'failed marker'
    assert_equal 0, fog.call_count(:start_scvmm_vm)
  end

  def test_terminal_failure_marks_the_completion_without_finishing_or_powering
    completion, fog, _resource, _events, cache = build_completion

    completion.fail(SCVMM_ID, error: 'The operation was canceled', job_id: 'job-1')

    assert_equal 'failed', cache.value['state']
    assert_equal 'job-1', cache.value['job_id']
    assert_equal 0, fog.call_count(:finish_scvmm_vm)
    assert_equal 0, fog.call_count(:start_scvmm_vm)
  end

  def test_a_terminal_job_cannot_overwrite_a_newer_terminal_marker
    completion, = build_completion

    completion.write_ready(SCVMM_ID, vm_id: VM_ID, job_id: 'job-old')
    completion.write_failed(SCVMM_ID, error: 'new job failed', job_id: 'job-new')

    assert_equal 'ready', completion.marker_snapshot(SCVMM_ID)['state']
    assert_equal 'job-old', completion.marker_snapshot(SCVMM_ID)['job_id']
  end

  def test_a_newer_terminal_marker_replaces_an_older_pending_marker
    completion, = build_completion

    assert completion.write_pending(SCVMM_ID, job_id: 'job-old', deadline_at: Time.now.to_i + 600)
    generation = completion.marker_snapshot(SCVMM_ID)['generation']
    assert completion.write_ready(SCVMM_ID, vm_id: VM_ID, job_id: 'job-new', generation: generation + 1)

    marker = completion.marker_snapshot(SCVMM_ID)
    assert_equal 'ready', marker['state']
    assert_equal 'job-new', marker['job_id']
    assert_equal VM_ID, marker['vm_id']
  end

  def test_a_stale_failed_marker_cannot_replace_a_newer_pending_marker
    completion, = build_completion

    assert completion.write_pending(SCVMM_ID, job_id: 'job-new', deadline_at: Time.now.to_i + 600)
    refute completion.write_failed(SCVMM_ID, error: 'old job failed', job_id: 'job-old')

    marker = completion.marker_snapshot(SCVMM_ID)
    assert_equal 'pending', marker['state']
    assert_equal 'job-new', marker['job_id']
  end

  def test_stale_ready_and_finished_markers_cannot_replace_a_newer_pending_marker
    %i[ready finished].each do |state|
      completion, = build_completion
      assert completion.write_pending(SCVMM_ID, job_id: 'job-new', deadline_at: Time.now.to_i + 600)
      generation = completion.marker_snapshot(SCVMM_ID)['generation']

      written = if state == :ready
                  completion.write_ready(SCVMM_ID, vm_id: VM_ID, job_id: 'job-old',
                                                   generation: generation - 1)
                else
                  completion.write_finished(SCVMM_ID, vm_id: VM_ID, job_id: 'job-old',
                                                      generation: generation - 1)
                end

      refute written
      marker = completion.marker_snapshot(SCVMM_ID)
      assert_equal 'pending', marker['state']
      assert_equal 'job-new', marker['job_id']
    end
  end

  def test_a_stale_job_is_refused_before_finish_machine
    completion, fog, _resource, _events, cache = build_completion
    completion.write_pending(SCVMM_ID, job_id: 'job-new', deadline_at: Time.now.to_i + 600)

    assert_raises(Foreman::Exception) { finish(completion, job_id: 'job-old') }

    assert_equal 0, fog.call_count(:get_scvmm_vm)
    assert_equal 0, fog.call_count(:finish_scvmm_vm)
    assert_equal 0, fog.call_count(:start_scvmm_vm)
    assert_equal 'job-new', cache.value['job_id']
  end

  def test_a_job_replaced_during_finish_is_fenced
    completion, _fog, resource, = build_completion
    worker = ForemanHyperv::ScvmmJobCompletion.new(resource)
    completion.write_pending(SCVMM_ID, job_id: 'job-old', deadline_at: Time.now.to_i + 600)
    completion.define_singleton_method(:finish_machine) do |*_args, **_kwargs|
      worker.write_pending(SCVMM_ID, job_id: 'job-new', deadline_at: Time.now.to_i + 900)
      VM_ID
    end

    error = assert_raises(Foreman::Exception) { finish(completion, job_id: 'job-old') }

    assert_includes error.message, 'stale'
    assert_equal 'job-new', completion.marker_snapshot(SCVMM_ID)['job_id']
  end

  def test_a_replacement_during_finish_fences_stale_terminal_writes
    { 'finished' => true, 'ready' => false }.each do |state, start_after|
      completion, _fog, resource, = build_completion
      worker = ForemanHyperv::ScvmmJobCompletion.new(resource)
      assert completion.write_pending(SCVMM_ID, job_id: 'job-old', deadline_at: Time.now.to_i + 600)
      original = completion.method(:write_terminal!)
      completion.define_singleton_method(:write_terminal!) do |terminal, scvmm_id, vm_id:, job_id:, **kwargs|
        worker.write_pending(SCVMM_ID, job_id: 'job-new', deadline_at: Time.now.to_i + 900) if terminal == state
        original.call(terminal, scvmm_id, vm_id: vm_id, job_id: job_id, **kwargs)
      end

      assert_raises(Foreman::Exception) do
        finish(completion, start_after: start_after, job_id: 'job-old')
      end
      marker = completion.marker_snapshot(SCVMM_ID)
      assert_equal 'pending', marker['state']
      assert_equal 'job-new', marker['job_id']
    end
  end

  def test_a_replacement_during_ready_publication_does_not_return_the_old_vm
    completion, = build_completion
    cache = Rails.cache
    replacement = { 'state' => 'pending', 'job_id' => 'job-new', 'write_token' => 'new' }
    cache.after_write = lambda do |_key, value|
      next unless value.is_a?(Hash) && value['state'] == 'ready' && value['job_id'] == 'job-old'

      cache.after_write = nil
      cache.write(completion.ready_key(SCVMM_ID), replacement)
    end

    error = assert_raises(Foreman::Exception) do
      finish(completion, start_after: false, job_id: 'job-old')
    end

    assert_includes error.message, 'stale'
    assert_equal replacement, completion.marker_snapshot(SCVMM_ID)
  end

  def test_a_replacement_before_start_prevents_power_on
    completion, fog, = build_completion(host: Object.new)
    cache = Rails.cache
    replacement = { 'state' => 'pending', 'job_id' => 'job-new', 'write_token' => 'new' }
    cache.after_write = lambda do |_key, value|
      next unless value.is_a?(Hash) && value['state'] == 'finished' && value['job_id'] == 'job-old'

      cache.after_write = nil
      cache.write(completion.ready_key(SCVMM_ID), replacement)
    end

    assert_raises(Foreman::Exception) { finish(completion, job_id: 'job-old') }

    assert_equal 0, fog.call_count(:start_scvmm_vm)
    assert_equal replacement, completion.marker_snapshot(SCVMM_ID)
  end

  def test_a_replacement_before_retry_start_prevents_power_on
    completion, fog, = build_completion
    completion.write_finished(SCVMM_ID, vm_id: VM_ID, job_id: 'job-old')
    cache = Rails.cache
    replacement = { 'state' => 'pending', 'job_id' => 'job-new', 'write_token' => 'new' }
    cache.after_read = lambda do |key|
      next unless key == completion.ready_key(SCVMM_ID)

      cache.after_read = nil
      cache.write(key, replacement)
    end

    assert_raises(Foreman::Exception) { finish(completion, job_id: 'job-old') }

    assert_equal 0, fog.call_count(:start_scvmm_vm)
    assert_equal replacement, completion.marker_snapshot(SCVMM_ID)
  end

  def test_an_unscoped_finish_rejects_a_tagged_marker_from_another_job
    completion, fog, _resource, _events, cache = build_completion
    completion.write_ready(SCVMM_ID, vm_id: VM_ID, job_id: 'job-other')

    error = assert_raises(Foreman::Exception) { finish(completion, job_id: nil) }

    assert_includes error.message, 'stale'
    assert_equal 0, fog.call_count(:get_scvmm_vm)
    assert_equal 0, fog.call_count(:finish_scvmm_vm)
    assert_equal 0, fog.call_count(:start_scvmm_vm)
    assert_equal 'job-other', cache.value['job_id']
  end

  def test_an_unscoped_ready_replacement_is_rejected
    completion, = build_completion
    cache = Rails.cache
    replacement = { 'state' => 'ready', 'job_id' => 'job-new', 'vm_id' => VM_ID,
                    'write_token' => 'new' }
    cache.after_write = lambda do |_key, value|
      next unless value.is_a?(Hash) && value['state'] == 'ready' && value['job_id'].blank?

      cache.after_write = nil
      cache.write(completion.ready_key(SCVMM_ID), replacement)
    end

    error = assert_raises(Foreman::Exception) do
      finish(completion, start_after: false, job_id: nil)
    end

    assert_includes error.message, 'stale'
    assert_equal replacement, completion.marker_snapshot(SCVMM_ID)
  end

  def test_an_unscoped_finish_accepts_a_legacy_ready_marker
    completion, = build_completion
    completion.write_ready(SCVMM_ID, vm_id: VM_ID)

    assert_equal VM_ID, finish(completion, job_id: nil)
  end

  def test_a_new_pending_marker_replaces_the_previous_job_marker
    completion, = build_completion
    completion.write_pending(SCVMM_ID, job_id: 'job-old', deadline_at: Time.now.to_i + 600)

    completion.write_pending(SCVMM_ID, job_id: 'job-new', deadline_at: Time.now.to_i + 900)

    marker = completion.marker_snapshot(SCVMM_ID)
    assert_equal 'pending', marker['state']
    assert_equal 'job-new', marker['job_id']
  end

  def test_a_delayed_old_pending_write_cannot_replace_a_newer_terminal_marker
    %w[ready failed].each do |terminal|
      completion, _fog, resource, = build_completion
      cache = Rails.cache
      worker = ForemanHyperv::ScvmmJobCompletion.new(resource)
      old_lock_started = Queue.new
      release_old_lock = Queue.new
      block_lock = true
      cache.before_lock = lambda do |key, _value|
        next unless key.end_with?('/lock') && block_lock

        block_lock = false
        old_lock_started << true
        release_old_lock.pop
      end

      begin
        old_thread = Thread.new do
          completion.write_pending(SCVMM_ID, job_id: 'job-old', deadline_at: Time.now.to_i + 600)
        end
        Timeout.timeout(1) { old_lock_started.pop }
        if terminal == 'ready'
          worker.write_ready(SCVMM_ID, vm_id: VM_ID, job_id: 'job-new')
        else
          worker.write_failed(SCVMM_ID, error: 'new job failed', job_id: 'job-new')
        end
        release_old_lock << true
        old_thread.join

        marker = completion.marker_snapshot(SCVMM_ID)
        assert_equal terminal, marker['state'],
                     "a delayed old pending write replaced the #{terminal} marker"
        assert_equal 'job-new', marker['job_id']

        worker.write_pending(SCVMM_ID, job_id: 'job-next', deadline_at: Time.now.to_i + 900)
        assert_equal 'pending', completion.marker_snapshot(SCVMM_ID)['state'],
                     'a genuinely newer pending job can replace the terminal marker'
      ensure
        release_old_lock << true if old_thread&.alive?
        old_thread&.join
      end
    end
  end

  def test_a_same_job_pending_write_cannot_resurrect_a_terminal_marker
    %w[ready failed finished].each do |terminal|
      completion, _fog, _resource, = build_completion
      if terminal == 'ready'
        completion.write_ready(SCVMM_ID, vm_id: VM_ID, job_id: 'job-1')
      elsif terminal == 'failed'
        completion.write_failed(SCVMM_ID, error: 'failed', job_id: 'job-1')
      else
        completion.write_finished(SCVMM_ID, vm_id: VM_ID, job_id: 'job-1')
      end

      completion.write_pending(SCVMM_ID, job_id: 'job-1', deadline_at: Time.now.to_i + 600)

      assert_equal terminal, completion.marker_snapshot(SCVMM_ID)['state']
      assert_equal 'job-1', completion.marker_snapshot(SCVMM_ID)['job_id']
    end
  end

  def test_identified_pending_replaces_a_legacy_terminal_marker_without_increment
    [NotImplementedError, nil].each do |failure|
      completion, = build_completion
      if failure
        Rails.cache.stubs(:increment).raises(failure)
      else
        Rails.cache.stubs(:increment).returns(nil)
      end
      completion.write_ready(SCVMM_ID, vm_id: VM_ID)

      assert completion.write_pending(SCVMM_ID, job_id: 'job-new', deadline_at: Time.now.to_i + 600)
      assert_equal 'pending', completion.marker_snapshot(SCVMM_ID)['state']
      assert_equal 'job-new', completion.marker_snapshot(SCVMM_ID)['job_id']
    end
  end

  def test_an_unsupported_increment_fails_closed_for_terminal_replacement
    completion, = build_completion
    cache = Rails.cache
    cache.stubs(:increment).raises(NotImplementedError)

    completion.write_pending(SCVMM_ID, job_id: 'job-old', deadline_at: Time.now.to_i + 600)
    completion.write_ready(SCVMM_ID, vm_id: VM_ID, job_id: 'job-old')
    completion.write_pending(SCVMM_ID, job_id: 'job-new', deadline_at: Time.now.to_i + 900)

    assert_equal 'ready', completion.marker_snapshot(SCVMM_ID)['state']
    assert_equal 'job-old', completion.marker_snapshot(SCVMM_ID)['job_id']
  end

  def test_a_nil_increment_uses_the_same_terminal_fallback
    completion, = build_completion
    Rails.cache.stubs(:increment).returns(nil)

    completion.write_pending(SCVMM_ID, job_id: 'job-old', deadline_at: Time.now.to_i + 600)
    completion.write_ready(SCVMM_ID, vm_id: VM_ID, job_id: 'job-old')
    completion.write_pending(SCVMM_ID, job_id: 'job-new', deadline_at: Time.now.to_i + 900)

    assert_equal 'ready', completion.marker_snapshot(SCVMM_ID)['state']
  end

  def test_a_nil_revision_rejects_a_stale_pending_write
    completion, = build_completion
    cache = Rails.cache
    key = completion.ready_key(SCVMM_ID)
    replacement = { 'state' => 'pending', 'job_id' => 'job-new', 'write_token' => 'new' }
    cache.write(key, replacement)
    Rails.cache.stubs(:increment).returns(nil)

    refute completion.write_pending(SCVMM_ID, job_id: 'job-old', deadline_at: Time.now.to_i + 600)

    assert_equal replacement, completion.marker_snapshot(SCVMM_ID)
  end

  def test_release_does_not_delete_a_replacement_lease_without_atomic_delete
    completion, = build_completion
    cache = Rails.cache
    cache.atomic_release = false
    lock_key = "#{completion.ready_key(SCVMM_ID)}/lock"
    cache.write(lock_key, 'old-owner', unless_exist: true)
    cache.expire(lock_key)
    cache.write(lock_key, 'new-owner', unless_exist: true)

    completion.send(:release_marker_lock, lock_key, 'old-owner')

    assert_equal 'new-owner', cache.read(lock_key)
  end

  def test_non_cas_release_does_not_delete_a_replacement_lease
    completion, = build_completion
    cache = Rails.cache
    cache.singleton_class.undef_method(:compare_and_delete)
    lock_key = "#{completion.ready_key(SCVMM_ID)}/write"
    cache.write(lock_key, 'old-owner', unless_exist: true)
    cache.before_lock_read = lambda do |key|
      next unless key == lock_key

      cache.before_lock_read = nil
      cache.expire(lock_key)
      cache.write(lock_key, 'replacement-owner', unless_exist: true)
    end

    completion.send(:release_write_lock, cache, lock_key, 'old-owner')
    cache.before_lock_read = nil

    assert cache.read(lock_key), 'the replacement lease was deleted'
  end

  def test_a_writer_is_fenced_when_its_lease_expires_before_the_write
    completion, _fog, resource, = build_completion
    cache = Rails.cache
    worker = ForemanHyperv::ScvmmJobCompletion.new(resource)
    lock_key = "#{completion.ready_key(SCVMM_ID)}/lock"
    cache.before_marker_write = lambda do |_key, value|
      next unless value['job_id'] == 'job-old'

      cache.expire(lock_key)
      worker.write_ready(SCVMM_ID, vm_id: VM_ID, job_id: 'job-new')
    end

    completion.write_pending(SCVMM_ID, job_id: 'job-old', deadline_at: Time.now.to_i + 600)

    assert_equal 'ready', completion.marker_snapshot(SCVMM_ID)['state']
    assert_equal 'job-new', completion.marker_snapshot(SCVMM_ID)['job_id']
  end

  def test_a_successful_pending_write_succeeds_after_its_lease_expires
    completion, = build_completion
    cache = Rails.cache
    lock_key = "#{completion.ready_key(SCVMM_ID)}/lock"
    cache.after_write = lambda do |key, _value|
      cache.expire(lock_key) if key == completion.ready_key(SCVMM_ID)
    end

    assert completion.write_pending(SCVMM_ID, job_id: 'job-1', deadline_at: Time.now.to_i + 600)
    assert_equal 'pending', cache.value['state']
  end

  def test_a_cache_without_atomic_replacement_fails_closed_for_a_replacement
    completion, = build_completion
    cache = Rails.cache
    cache.singleton_class.undef_method(:compare_and_delete)
    cache.singleton_class.undef_method(:delete)
    assert completion.write_pending(SCVMM_ID, job_id: 'job-1', deadline_at: Time.now.to_i + 600)

    refute completion.write_ready(SCVMM_ID, vm_id: VM_ID, job_id: 'job-1')
    assert_equal 'pending', completion.marker_snapshot(SCVMM_ID)['state']
    assert_equal 'job-1', completion.marker_snapshot(SCVMM_ID)['job_id']
  end

  def test_a_real_memory_store_replaces_pending_with_terminal
    completion, = build_completion
    Rails.stubs(:cache).returns(ActiveSupport::Cache::MemoryStore.new)

    assert completion.write_pending(SCVMM_ID, job_id: 'job-1', deadline_at: Time.now.to_i + 600)
    assert completion.write_ready(SCVMM_ID, vm_id: VM_ID, job_id: 'job-1')

    marker = completion.marker_snapshot(SCVMM_ID)
    assert_equal 'ready', marker['state']
    assert_equal 'job-1', marker['job_id']
    assert_equal VM_ID, marker['vm_id']
    key = completion.ready_key(SCVMM_ID)
    assert_nil Rails.cache.read("#{key}/lock")
    assert_nil Rails.cache.read("#{key}/write")
  end

  def test_a_failed_cas_replacement_restores_the_pending_marker
    completion, = build_completion
    cache = Rails.cache
    assert completion.write_pending(SCVMM_ID, job_id: 'job-old', deadline_at: Time.now.to_i + 600)
    previous = completion.marker_snapshot(SCVMM_ID)
    cache.failed_write_state = 'ready'

    refute completion.write_ready(SCVMM_ID, vm_id: VM_ID, job_id: 'job-old')

    assert_equal previous, completion.marker_snapshot(SCVMM_ID)
  end

  def test_a_failed_non_cas_replacement_restores_the_pending_marker
    completion, = build_completion
    cache = Rails.cache
    cache.singleton_class.undef_method(:compare_and_delete)
    assert completion.write_pending(SCVMM_ID, job_id: 'job-1', deadline_at: Time.now.to_i + 600)
    cache.failed_terminal_state = 'ready'
    cache.expire("#{completion.ready_key(SCVMM_ID)}/lock")

    refute completion.write_ready(SCVMM_ID, vm_id: VM_ID, job_id: 'job-1')

    assert_equal 'pending', completion.marker_snapshot(SCVMM_ID)['state']
    assert_equal 'job-1', completion.marker_snapshot(SCVMM_ID)['job_id']
  end

  def test_a_crashed_non_cas_write_lease_expires_and_recovers
    completion, = build_completion
    cache = Rails.cache
    cache.singleton_class.undef_method(:compare_and_delete)
    assert completion.write_pending(SCVMM_ID, job_id: 'job-1', deadline_at: Time.now.to_i + 600)
    marker_key = completion.ready_key(SCVMM_ID)
    cache.expire("#{marker_key}/lock")
    cache.write("#{marker_key}/write", 'crashed-writer', unless_exist: true, expires_in: 0.01)

    assert completion.write_ready(SCVMM_ID, vm_id: VM_ID, job_id: 'job-1')
    assert_equal 'ready', completion.marker_snapshot(SCVMM_ID)['state']
  end

  def test_a_non_cas_delete_does_not_restore_a_marker_written_by_another_writer
    completion, _fog, resource, = build_completion
    cache = Rails.cache
    cache.singleton_class.undef_method(:compare_and_delete)
    worker = ForemanHyperv::ScvmmJobCompletion.new(resource)
    marker_key = completion.ready_key(SCVMM_ID)
    lock_key = "#{marker_key}/lock"
    assert completion.write_pending(SCVMM_ID, job_id: 'job-old', deadline_at: Time.now.to_i + 600)
    cache.expire(lock_key)

    lock_reads = 0
    other_writer_written = false
    cache.before_lock_read = lambda do |key|
      next unless key == lock_key

      lock_reads += 1
      next unless lock_reads == 2

      cache.before_lock_read = nil
      cache.expire(lock_key)
      cache.expire(marker_key)
      other_writer_written = worker.write_ready(SCVMM_ID, vm_id: VM_ID, job_id: 'job-new')
    end

    refute completion.write_ready(SCVMM_ID, vm_id: VM_ID, job_id: 'job-old')
    assert other_writer_written
    assert_equal 'ready', completion.marker_snapshot(SCVMM_ID)['state']
    assert_equal 'job-new', completion.marker_snapshot(SCVMM_ID)['job_id']
  end

  def test_a_failed_terminal_write_does_not_return_success_with_a_pending_marker
    { 'finished' => true, 'ready' => false }.each do |state, start_after|
      completion, fog, = build_completion
      completion.write_pending(SCVMM_ID, job_id: 'job-1', deadline_at: Time.now.to_i + 600)
      Rails.cache.failed_terminal_state = state

      error = assert_raises(Foreman::Exception) { finish(completion, start_after: start_after) }

      assert_includes error.message, "#{state} marker"
      assert_equal 'pending', completion.marker_snapshot(SCVMM_ID)['state']
      assert_equal 0, fog.call_count(:start_scvmm_vm)
    end
  end

  def test_a_cache_without_compare_and_delete_fails_closed_when_the_lease_is_lost
    completion, _fog, resource, = build_completion
    cache = Rails.cache
    cache.singleton_class.undef_method(:compare_and_delete)
    worker = ForemanHyperv::ScvmmJobCompletion.new(resource)
    lock_key = "#{completion.ready_key(SCVMM_ID)}/lock"
    cache.before_marker_write = lambda do |_key, value|
      next unless value['job_id'] == 'job-old'

      cache.expire(lock_key)
      worker.write_ready(SCVMM_ID, vm_id: VM_ID, job_id: 'job-new')
    end

    refute completion.write_pending(SCVMM_ID, job_id: 'job-old', deadline_at: Time.now.to_i + 600)
    assert_equal 'ready', cache.value['state']
    assert_equal 'job-new', cache.value['job_id']
  end

  def test_an_old_writer_cannot_overwrite_a_new_marker_after_its_read
    completion, _fog, resource, = build_completion
    cache = Rails.cache
    completion.write_pending(SCVMM_ID, job_id: 'job-old', deadline_at: Time.now.to_i + 600)
    # A separate completion represents another Puma worker sharing this cache.
    worker = ForemanHyperv::ScvmmJobCompletion.new(resource)

    old_write_started = Queue.new
    release_old_write = Queue.new
    new_write_finished = Queue.new
    cache.before_write = lambda do |_key, value|
      next unless value.is_a?(Hash) && value['state'] == 'pending' && value['job_id'] == 'job-old'

      cache.before_write = nil
      old_write_started << true
      release_old_write.pop
    end
    cache.after_write = lambda do |_key, value|
      new_write_finished << true if value.is_a?(Hash) && value['job_id'] == 'job-new'
    end

    old_thread = Thread.new do
      completion.write_pending(SCVMM_ID, job_id: 'job-old', deadline_at: Time.now.to_i + 600)
    end
    Timeout.timeout(1) { old_write_started.pop }
    new_thread = Thread.new do
      worker.write_pending(SCVMM_ID, job_id: 'job-new', deadline_at: Time.now.to_i + 900)
    end

    begin
      Timeout.timeout(0.2) { new_write_finished.pop }
    rescue Timeout::Error
      # The per-key lock makes the new writer wait for the old critical section.
    end
    release_old_write << true
    [old_thread, new_thread].each(&:join)

    marker = completion.marker_snapshot(SCVMM_ID)
    assert_equal 'job-new', marker['job_id']
    assert_equal 'pending', marker['state']
  ensure
    release_old_write << true if old_thread&.alive?
    [old_thread, new_thread].compact.each(&:join)
  end

  def test_reversed_interleaving_cannot_leave_an_older_final_marker
    completion, _fog, resource, = build_completion
    cache = Rails.cache
    worker = ForemanHyperv::ScvmmJobCompletion.new(resource)
    completion.write_pending(SCVMM_ID, job_id: 'job-old', deadline_at: Time.now.to_i + 600)
    lock_key = "#{completion.ready_key(SCVMM_ID)}/lock"
    old_write, new_write, old_done, release_old, release_new = Array.new(5) { Queue.new }
    new_thread = nil
    stalled = {}
    cache.before_write = lambda do |_key, value|
      next unless value.is_a?(Hash) && value['state'] == 'ready' && !stalled[value['job_id']]

      stalled[value['job_id']] = true
      if value['job_id'] == 'job-old'
        old_write << true
        cache.expire(lock_key)
        new_thread = Thread.new { worker.write_ready(SCVMM_ID, vm_id: VM_ID, job_id: 'job-new') }
        release_old.pop
      elsif value['job_id'] == 'job-new'
        new_write << true
        release_new.pop
      end
    end
    old_thread = Thread.new { old_done << completion.write_ready(SCVMM_ID, vm_id: VM_ID, job_id: 'job-old') }

    begin
      Timeout.timeout(1) { old_write.pop }
      Timeout.timeout(1) { new_write.pop }
      release_old << true
      Timeout.timeout(1) { old_done.pop }
      release_new << true
    ensure
      release_old << true if old_thread&.alive?
      release_new << true if new_thread&.alive?
      [old_thread, new_thread].compact.each(&:join)
    end

    marker = completion.marker_snapshot(SCVMM_ID)
    assert_equal 'ready', marker['state']
    assert_equal 'job-new', marker['job_id']
  end

  # rubocop:disable-next Metrics/MethodLength -- the queues pin the reversed publication interleaving
  def test_non_cas_lease_expiry_reversed_finish_preserves_replacement
    completion, _fog, resource, = build_completion(host: Object.new)
    cache = Rails.cache
    cache.singleton_class.undef_method(:compare_and_delete)
    worker = ForemanHyperv::ScvmmJobCompletion.new(resource)
    completion.write_pending(SCVMM_ID, job_id: 'job-old', deadline_at: Time.now.to_i + 600)
    marker_key = completion.ready_key(SCVMM_ID)
    old_delete = Queue.new
    new_write = Queue.new
    old_done = Queue.new
    release_old = Queue.new
    release_new = Queue.new
    new_thread = nil
    cache.after_delete = lambda do |deleted_key|
      next unless deleted_key == marker_key

      cache.after_delete = nil
      old_delete << true
      cache.expire("#{marker_key}/lock")
      cache.expire("#{marker_key}/write")
      new_thread = Thread.new { worker.write_ready(SCVMM_ID, vm_id: VM_ID, job_id: 'job-new') }
      release_old.pop
    end
    cache.before_write = lambda do |_key, value|
      next unless value.is_a?(Hash) && value['state'] == 'ready' && value['job_id'] == 'job-new'

      new_write << true
      release_new.pop
    end
    old_thread = Thread.new do
      finish(completion, start_after: false, job_id: 'job-old')
      old_done << :written
    rescue Foreman::Exception => e
      old_done << e
    end

    begin
      Timeout.timeout(5) { old_delete.pop }
      release_old << true
      Timeout.timeout(5) { new_write.pop }
      release_new << true
      old_result = Timeout.timeout(5) { old_done.pop }
      [old_thread, new_thread].compact.each(&:join)
    ensure
      release_old << true if old_thread&.alive?
      release_new << true if new_thread&.alive?
      [old_thread, new_thread].compact.each(&:join)
    end

    assert_instance_of Foreman::Exception, old_result
    marker = completion.marker_snapshot(SCVMM_ID)
    assert_equal 'ready', marker['state']
    assert_equal 'job-new', marker['job_id']
  end

  def test_non_cas_delete_false_does_not_resurrect_expired_marker
    completion, = build_completion
    cache = Rails.cache
    cache.singleton_class.undef_method(:compare_and_delete)
    key = completion.ready_key(SCVMM_ID)
    lock_key = "#{key}/lock"
    old_marker = { 'state' => 'pending', 'job_id' => 'job-old', 'write_token' => 'old' }
    replacement = { 'state' => 'ready', 'job_id' => 'job-new', 'write_token' => 'new' }
    cache.write(key, old_marker)
    cache.write(lock_key, 'old-owner', unless_exist: true)
    cache.before_delete = lambda do |deleted_key|
      next unless deleted_key == key

      cache.before_delete = nil
      cache.expire(key)
    end

    written = completion.send(:replace_marker_without_compare_and_delete, key, old_marker, replacement,
                              3600, { lock_key: lock_key, token: 'old-owner', revision: nil })

    refute written
    assert_empty completion.marker_snapshot(SCVMM_ID)
  end

  def test_fenced_write_restores_prior_marker
    completion, = build_completion
    cache = Rails.cache
    cache.singleton_class.undef_method(:compare_and_delete)
    key = completion.ready_key(SCVMM_ID)
    lock_key = "#{key}/lock"
    previous = { 'state' => 'pending', 'job_id' => 'job-old', 'write_token' => 'old' }
    cache.write(key, previous)
    cache.after_write = lambda do |written_key, value|
      next unless written_key == key && value.is_a?(Hash) && value['state'] == 'ready'

      cache.after_write = nil
      cache.write(lock_key, 'replacement-owner')
    end

    refute completion.write_ready(SCVMM_ID, vm_id: VM_ID, job_id: 'job-old')

    assert_equal previous, completion.marker_snapshot(SCVMM_ID)
  end

  def test_fenced_write_without_prior_marker_leaves_no_stale_marker
    completion, = build_completion
    cache = Rails.cache
    cache.singleton_class.undef_method(:compare_and_delete)
    key = completion.ready_key(SCVMM_ID)
    lock_key = "#{key}/lock"
    published = { 'state' => 'ready', 'job_id' => 'job-old', 'write_token' => 'new' }
    cache.write(key, published)
    cache.write(lock_key, 'replacement-owner')

    completion.send(:rollback_marker_write, key, published,
                    { lock_key: lock_key, token: 'old-owner', current: {}, expires_in: 3600 })

    assert_empty completion.marker_snapshot(SCVMM_ID)
  end

  def test_fenced_rollback_preserves_concurrent_replacement
    completion, = build_completion
    cache = Rails.cache
    cache.singleton_class.undef_method(:compare_and_delete)
    key = completion.ready_key(SCVMM_ID)
    old_marker = { 'state' => 'ready', 'job_id' => 'job-old', 'write_token' => 'old' }
    replacement = { 'state' => 'ready', 'job_id' => 'job-new', 'write_token' => 'new' }
    cache.write(key, replacement)

    completion.send(:rollback_marker_write, key, old_marker,
                    { lock_key: "#{key}/lock", token: 'old-owner', current: old_marker, expires_in: 3600 })

    assert_equal replacement, completion.marker_snapshot(SCVMM_ID)
  end

  def test_non_cas_rollback_preserves_replacement_before_delete
    completion, = build_completion
    cache = Rails.cache
    cache.singleton_class.undef_method(:compare_and_delete)
    key = completion.ready_key(SCVMM_ID)
    old_marker = { 'state' => 'ready', 'job_id' => 'job-old', 'write_token' => 'old' }
    replacement = { 'state' => 'ready', 'job_id' => 'job-new', 'write_token' => 'new' }
    cache.write(key, replacement, expires_in: 30)
    expires_at = cache.expires_at(key)

    completion.send(:rollback_marker_write, key, old_marker)

    assert_equal replacement, completion.marker_snapshot(SCVMM_ID)
    assert_equal expires_at, cache.expires_at(key)
  end

  def test_non_cas_rollback_rechecks_the_outer_lease
    completion, = build_completion
    cache = Rails.cache
    cache.singleton_class.undef_method(:compare_and_delete)
    key = completion.ready_key(SCVMM_ID)
    lock_key = "#{key}/lock"
    marker = { 'state' => 'ready', 'job_id' => 'job-old', 'write_token' => 'old' }
    cache.write(key, marker)
    cache.write(lock_key, 'new-owner')

    completion.send(:rollback_marker_write, key, marker, { lock_key: lock_key, token: 'old' })

    assert_equal marker, completion.marker_snapshot(SCVMM_ID)
  end

  def test_non_cas_replacement_does_not_restore_after_lease_loss
    completion, = build_completion
    cache = Rails.cache
    cache.singleton_class.undef_method(:compare_and_delete)
    key = completion.ready_key(SCVMM_ID)
    lock_key = "#{key}/lock"
    old_marker = { 'state' => 'pending', 'job_id' => 'job-old', 'write_token' => 'old' }
    replacement = { 'state' => 'ready', 'job_id' => 'job-new', 'write_token' => 'new' }
    cache.write(key, old_marker)
    cache.write(lock_key, 'old-owner', unless_exist: true)
    cache.before_delete = lambda do |deleted_key|
      next unless deleted_key == key

      cache.before_delete = nil
      cache.write(lock_key, 'new-owner')
      cache.write(key, replacement)
    end

    written = completion.send(:replace_marker_without_compare_and_delete, key, old_marker, replacement,
                              3600, { lock_key: lock_key, token: 'old-owner', revision: nil })

    refute written
    assert_empty completion.marker_snapshot(SCVMM_ID)
  end

  def test_non_cas_replacement_preserves_replacement_after_delete
    completion, = build_completion
    cache = Rails.cache
    cache.singleton_class.undef_method(:compare_and_delete)
    key = completion.ready_key(SCVMM_ID)
    lock_key = "#{key}/lock"
    old_marker = { 'state' => 'pending', 'job_id' => 'job-old', 'write_token' => 'old' }
    replacement = { 'state' => 'ready', 'job_id' => 'job-new', 'write_token' => 'new' }
    cache.write(key, old_marker)
    cache.write(lock_key, 'old-owner', unless_exist: true)
    cache.after_delete = lambda do |deleted_key|
      next unless deleted_key == key

      cache.after_delete = nil
      cache.write(lock_key, 'new-owner')
      cache.write(key, replacement)
    end

    written = completion.send(:replace_marker_without_compare_and_delete, key, old_marker, replacement,
                              3600, { lock_key: lock_key, token: 'old-owner', revision: nil })

    refute written
    assert_equal replacement, completion.marker_snapshot(SCVMM_ID)
  end

  def test_non_cas_replacement_restores_prior_marker_after_delete_crash
    completion, = build_completion
    cache = Rails.cache
    cache.singleton_class.undef_method(:compare_and_delete)
    key = completion.ready_key(SCVMM_ID)
    lock_key = "#{key}/lock"
    old_marker = { 'state' => 'pending', 'job_id' => 'job-old', 'write_token' => 'old' }
    replacement = { 'state' => 'ready', 'job_id' => 'job-new', 'write_token' => 'new' }
    cache.write(key, old_marker)
    cache.write(lock_key, 'old-owner', unless_exist: true)
    cache.after_delete = lambda do |deleted_key|
      next unless deleted_key == key

      cache.after_delete = nil
      raise 'cache crashed after delete'
    end

    written = completion.send(:replace_marker_without_compare_and_delete, key, old_marker, replacement,
                              3600, { lock_key: lock_key, token: 'old-owner', revision: nil })

    refute written
    assert_equal old_marker, completion.marker_snapshot(SCVMM_ID)
  end

  def test_non_cas_rollback_fails_closed_when_delete_lease_is_lost
    completion, = build_completion
    cache = Rails.cache
    cache.singleton_class.undef_method(:compare_and_delete)
    key = completion.ready_key(SCVMM_ID)
    lock_key = "#{key}/lock"
    marker = { 'state' => 'ready', 'job_id' => 'job-old', 'write_token' => 'old' }
    previous = { 'state' => 'pending', 'job_id' => 'job-old', 'write_token' => 'prior' }
    replacement = { 'state' => 'ready', 'job_id' => 'job-new', 'write_token' => 'new' }
    cache.write(key, marker)
    cache.write(lock_key, 'owner')
    deleted = false
    cache.before_delete = lambda do |deleted_key|
      next unless deleted_key == key

      deleted = true
      cache.write("#{key}/write", 'replacement-writer')
      cache.write(key, replacement)
    end

    completion.send(:rollback_marker_write, key, marker,
                    { lock_key: lock_key, token: 'owner', current: previous, expires_in: 3600 })

    assert deleted
    assert_empty completion.marker_snapshot(SCVMM_ID)
  end

  def test_non_cas_rollback_fails_closed_without_changing_ttl
    completion, = build_completion
    cache = Rails.cache
    cache.singleton_class.undef_method(:compare_and_delete)
    key = completion.ready_key(SCVMM_ID)
    marker = { 'state' => 'ready', 'job_id' => 'job-old', 'write_token' => 'old' }
    cache.write(key, marker, expires_in: 30)
    expires_at = cache.expires_at(key)

    completion.send(:rollback_marker_write, key, marker)

    assert_equal marker, completion.marker_snapshot(SCVMM_ID)
    assert_equal expires_at, cache.expires_at(key)
  end

  def test_identical_payload_reversed_interleaving_preserves_replacement
    completion, _fog, resource, = build_completion
    cache = Rails.cache
    worker = ForemanHyperv::ScvmmJobCompletion.new(resource)
    key = completion.ready_key(SCVMM_ID)
    deadline = Time.now.to_i + 600
    assert completion.write_pending(SCVMM_ID, job_id: 'job-1', deadline_at: deadline)
    first = cache.value
    assert worker.write_pending(SCVMM_ID, job_id: 'job-1', deadline_at: deadline)
    second = cache.value

    refute_equal first['write_token'], second['write_token']
    # The second writer won; deleting the first value must not remove it.
    completion.send(:delete_marker_write, key, first)

    assert_equal second, cache.value
  end

  def test_host_and_error_methods_keep_their_public_boundary
    completion, = build_completion(host: :host)

    assert_equal :host, completion.host_for_wait(SCVMM_ID)
    details = completion.error_details(error_code: '0x1', error_message: 'failed', recommended_action: 'retry')
    assert_includes details, 'code 0x1'
    assert_includes details, 'failed'
    assert_includes details, 'recommended: retry'
  end

  def test_poll_job_returns_the_job_status_and_payload
    completion, fog, = build_completion(job_answer: { id: 'job-1', status: 'Running' })

    assert_equal({ status: 'Running', job: { id: 'job-1', status: 'Running' } }, completion.poll_job('job-1'))
    assert_equal 1, fog.call_count(:get_scvmm_job)
  end

  def test_poll_job_returns_nil_status_for_a_non_hash_answer
    completion, = build_completion(job_answer: nil)

    assert_equal({ status: nil }, completion.poll_job('job-1'))
  end

  def test_poll_job_marks_a_missing_job_as_gone
    completion, = build_completion(job_answer: Fog::Errors::NotFound.new('gone'))

    assert_equal({ gone: true }, completion.poll_job('job-1'))
  end

  def test_poll_job_yields_a_read_error_and_keeps_polling
    completion, = build_completion(job_answer: Fog::Hyperv::Errors::ServiceError.new('dropped'))
    error = nil

    assert_equal({ status: nil }, completion.poll_job('job-1') { |e| error = e })
    assert_instance_of Fog::Hyperv::Errors::ServiceError, error
  end

  def test_a_finished_marker_retries_power_without_repeating_the_finish
    completion, fog, _resource, events, cache = build_completion
    fog.start_error = Foreman::Exception.new('power failed')

    assert_raises(Foreman::Exception) { finish(completion) }
    assert_equal 'finished', cache.value['state']
    assert_equal 1, fog.call_count(:finish_scvmm_vm)

    fog.start_error = nil
    assert_equal VM_ID, finish(completion)
    assert_equal 1, fog.call_count(:get_scvmm_vm)
    assert_equal 1, fog.call_count(:finish_scvmm_vm)
    assert_equal 2, fog.call_count(:start_scvmm_vm)
    assert_equal 1, events.count(:nics)
    assert_equal 1, events.count(:power_states_dropped)
    assert_equal 'ready', cache.value['state']
  end

  def test_the_finish_payload_combines_default_and_requested_pool_avoidance
    completion, fog, resource, = build_completion

    finish(completion,
           interfaces: [{ vm_network_id: 'net-1', mac_address_pool_id: 'row-pool' }],
           settings: { host_group: 'group-1', default_mac_pool: 'default-pool',
                       avoid_macs: ['00:16:d3:cc:00:01'], existing_adapter_ids: ['template-adapter'] })

    kwargs = fog.finish_kwargs
    assert_equal 'group-1', kwargs[:host_group]
    assert_equal 'default-pool', kwargs[:default_mac_pool]
    assert_equal ['template-adapter'], kwargs[:existing_adapter_ids]
    assert_equal [{ mac_address_pool: 'row-pool' }, { mac_address_pool: 'default-pool' }], resource.avoid_rows
    assert_equal ['00:16:d3:cc:00:01', '00:16:d3:cc:00:02'], kwargs[:avoid_macs]
  end

  def test_the_finish_payload_avoids_a_requested_row_pool_without_a_default_pool
    completion, fog, resource, = build_completion

    finish(completion, interfaces: [{ vm_network_id: 'net-1', mac_address_pool_id: 'row-pool' }])

    kwargs = fog.finish_kwargs
    assert_not kwargs.key?(:default_mac_pool)
    assert_empty kwargs[:existing_adapter_ids]
    assert_equal [{ mac_address_pool: 'row-pool' }], resource.avoid_rows
    assert_equal ['00:16:d3:cc:00:02'], kwargs[:avoid_macs]
  end
end
