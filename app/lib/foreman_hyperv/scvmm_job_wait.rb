# frozen_string_literal: true

module ForemanHyperv
  # Finishes an SCVMM create whose job outlived the create's immediate answer:
  # polls the job on spaced ticks — the Polling mixin suspends the action
  # between reads, so no worker thread is held — then reconciles the machine's
  # identity, runs the deferred NIC grants and power-on, and writes the
  # readiness marker the bootdisk pull waits on. The clients the run dials
  # close with it.
  class ScvmmJobWait < ::Actions::EntryAction
    include ::Dynflow::Action::Polling

    # The terminal vocabulary the create poll rides (the wire spells the
    # successes with ONE l, and a create can end SucceedWithInfo).
    SCVMM_JOB_TERMINAL = /Completed|SucceedWithInfo|Failed|Canceled/i
    SCVMM_JOB_SUCCESS = /Completed|SucceedWithInfo/i

    # Spaced ticks: frequent enough for a two-minute create, gentle enough for
    # a long one — capped at 30 s.
    POLL_INTERVALS = [5, 5, 10, 10, 15, 15, 30].freeze
    # The host commit gets a few spaced retries before the wait fails a host
    # create rather than power an orphan.
    HOST_CHECK_TICKS = 3
    DONE_STATES = %w[ready_to_finish failed timed_out].freeze
    RUNNING = { 'state' => 'running' }.freeze

    # The frozen input vocabulary — compute_resource_id, job_id, scvmm_id,
    # vm_name, deadline_at, host_expected, start_after, interfaces,
    # post_create_payload — as ONE positional Hash: the task chain flattens a
    # keyword call to positionals on the way to plan (measured on the pinned
    # stack: Ruby 3 bundles keywords at a *args boundary, and the execution
    # plan serializes and splats positionally), so the Hash IS the contract.
    def plan(args = {})
      # plan_self is what puts a RUN step in the execution plan (the
      # BootdiskPull lesson, verbatim): an input-only override leaves the task
      # "succeeding" in milliseconds having polled nothing.
      plan_self(args)
    end

    def run(event = nil)
      # A fresh world per tick: the tick before this one closed its clients in
      # the ensure below, and a carried-over resource would hand back a closed
      # client. Within one tick the memo keeps a single session dial.
      @compute_resource = nil
      super
      finish_scvmm_wait! if done?
    ensure
      ForemanHyperv::ClientRegistry.close_all
    end

    def done?
      task = external_task
      task.present? && DONE_STATES.include?(task['state'])
    end

    def invoke_external_task
      poll_job_state
    end

    def poll_external_task
      poll_job_state
    end

    def poll_intervals
      POLL_INTERVALS
    end

    def attempts_before_next_interval
      1
    end

    def humanized_name
      _('Wait for the SCVMM job to finish')
    end

    def humanized_input
      format(_('SCVMM job %<job>s for compute resource %<cr_id>s'),
             job: input[:job_id], cr_id: input[:compute_resource_id])
    end

    private

    # One read of the job and the verdict it composes. A read that cannot
    # answer is not a failed job (the wait keeps polling — one unreachable
    # read proves nothing); a job fog reports GONE is terminal on the spot.
    # The deadline fails the wait cleanly rather than reporting an
    # indeterminate success.
    def poll_job_state
      return timed_out_state if Time.now.to_i >= input[:deadline_at].to_i

      read = read_job
      return job_missing_state if read[:gone]
      return external_task || RUNNING if read[:status].nil?

      if read[:status].match?(SCVMM_JOB_SUCCESS)
        success_state
      elsif read[:status].match?(SCVMM_JOB_TERMINAL)
        failure_state(read)
      else
        RUNNING
      end
    end

    def read_job
      job = compute_resource.client.get_scvmm_job(id: input[:job_id])
      return { status: nil } unless job.is_a?(Hash)

      { status: job[:status].to_s, job: job }
    rescue Fog::Errors::NotFound
      { gone: true }
    rescue StandardError => e
      action_logger.warn("Hyperv: the SCVMM job read failed (#{e.class}); the wait keeps polling")
      { status: nil }
    end

    # Terminal success: a host create reconciles against its committed row —
    # the row gets a few spaced retries, then the wait fails rather than power
    # an orphan. A bare resource create has no row to wait for.
    def success_state
      return { 'state' => 'ready_to_finish' } unless Foreman::Cast.to_bool(input[:host_expected])

      host = compute_resource.scvmm_host_for_wait(input[:scvmm_id])
      return { 'state' => 'ready_to_finish' } if host

      ticks = (external_task || {}).fetch('host_miss_ticks', 0) + 1
      return host_missing_state(ticks) if ticks >= HOST_CHECK_TICKS

      { 'state' => 'running', 'host_miss_ticks' => ticks }
    end

    def failure_state(read)
      details = [format(_('The SCVMM job ended %<status>s.'), status: read[:status]),
                 compute_resource.scvmm_job_error_details(read[:job])].reject(&:blank?).join(' ')
      compute_resource.scvmm_finish_write_failed(input[:scvmm_id], error: details)
      { 'state' => 'failed', 'reason' => 'job_failed', 'error' => details }
    end

    def job_missing_state
      details = format(_('The SCVMM job %<job>s is no longer on the server; the create\'s outcome cannot ' \
                         'be tracked, and the task fails rather than poll a job that is gone.'),
                       job: safe_input(:job_id))
      compute_resource.scvmm_finish_write_failed(input[:scvmm_id], error: details)
      { 'state' => 'failed', 'reason' => 'job_missing', 'error' => details }
    end

    def host_missing_state(ticks)
      details = format(_('The SCVMM create job finished, but no Foreman host for the machine %<name>s ' \
                         '(SCVMM id %<scvmm_id>s) committed after %<ticks>s checks; the machine is not ' \
                         'powered on, and the task fails rather than reconcile an orphan.'),
                       name: safe_input(:vm_name), scvmm_id: safe_input(:scvmm_id), ticks: ticks)
      compute_resource.scvmm_finish_write_failed(input[:scvmm_id], error: details)
      { 'state' => 'failed', 'reason' => 'host_missing', 'error' => details }
    end

    def timed_out_state
      details = format(_('The SCVMM job %<job>s did not reach a terminal state within the resource\'s ' \
                         'job wait; the task fails rather than report an indeterminate success.'),
                       job: safe_input(:job_id))
      compute_resource.scvmm_finish_write_failed(input[:scvmm_id], error: details)
      { 'state' => 'timed_out', 'error' => details }
    end

    # The completion: a failure or a timeout raises with the job's own
    # sanitized detail (never an indeterminate success); readiness
    # reconciles once — a resumed action finds the marker already written and
    # answers it, so the reconciliation runs once per finish whatever the
    # restart count.
    def finish_scvmm_wait!
      task = external_task || {}
      raise Foreman::Exception, task['error'].to_s unless task['state'] == 'ready_to_finish'

      cr = compute_resource
      marker = cr.scvmm_finish_read_ready(input[:scvmm_id])
      return if marker.is_a?(Hash) && marker['state'] == 'ready'

      vm_id = cr.scvmm_finish_job_wait(input[:scvmm_id],
                                       start_after: Foreman::Cast.to_bool(input[:start_after]),
                                       interfaces: input[:interfaces],
                                       host_expected: Foreman::Cast.to_bool(input[:host_expected]),
                                       vm_name: input[:vm_name],
                                       settings: scvmm_post_create_settings)
      cr.scvmm_finish_write_ready(input[:scvmm_id], vm_id: vm_id)
    end

    # The post-create settings ride the payload: the cloud the create rated
    # with, the HA ask, and the ordered preferred owners. Key-indifferent:
    # serialization may answer either spelling; an absent ask rides no key.
    def scvmm_post_create_settings
      payload = (input[:post_create_payload] || {}).with_indifferent_access
      {
        cloud: payload[:cloud],
        highly_available: payload[:highly_available],
        preferred_owners: payload[:preferred_owners]
      }.compact
    end

    # One dial per tick: the resource is found once and its client memoized
    # for the whole execution (run resets the memo between ticks).
    def compute_resource
      @compute_resource ||= ::ComputeResource.unscoped.find(input[:compute_resource_id])
    end

    # The task input's own values ride Text.sanitize into every refusal the
    # wait composes: the machine name and identities answer from the SCVMM
    # server, and a refusal reaches Foreman's sprintf (a stray % or control
    # character in a value must not join it).
    def safe_input(key)
      ForemanHyperv::Text.sanitize(input[key])
    end
  end
end
