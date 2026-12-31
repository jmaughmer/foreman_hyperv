# frozen_string_literal: true

module ForemanHyperv
  # Finishes an SCVMM create whose job still runs, polling without holding a worker.
  class ScvmmJobWait < ::Actions::EntryAction
    include ::Dynflow::Action::Polling

    # The wire spells successes with ONE l, and a create can end SucceedWithInfo.
    SCVMM_JOB_TERMINAL = /Completed|SucceedWithInfo|Failed|Canceled/i
    SCVMM_JOB_SUCCESS = /Completed|SucceedWithInfo/i

    # Frequent ticks suit a two-minute create; a long one settles at the cap.
    POLL_INTERVALS = [5, 5, 10, 10, 15, 15, 30].freeze
    HOST_CHECK_TICKS = 3
    DONE_STATES = %w[ready_to_finish failed timed_out].freeze
    RUNNING = { 'state' => 'running' }.freeze

    # The task chain serializes the input and would turn keywords into positional arguments.
    def plan(args = {})
      plan_self(args)
    end

    def run(event = nil)
      @compute_resource = nil
      @completion = nil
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
      format(_('SCVMM job %{job} for compute resource %{cr_id}'),
             job: input[:job_id], cr_id: input[:compute_resource_id])
    end

    private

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
      completion.poll_job(input[:job_id]) do |error|
        action_logger.warn("Hyperv: the SCVMM job read failed (#{error.class}); the wait keeps polling")
      end
    end

    # A host create waits for its committed row rather than powering an orphan.
    def success_state
      return { 'state' => 'ready_to_finish' } unless Foreman::Cast.to_bool(input[:host_expected])

      host = completion.host_for_wait(input[:scvmm_id])
      return { 'state' => 'ready_to_finish' } if host

      ticks = (external_task || {}).fetch('host_miss_ticks', 0) + 1
      return host_missing_state(ticks) if ticks >= HOST_CHECK_TICKS

      { 'state' => 'running', 'host_miss_ticks' => ticks }
    end

    def failure_state(read)
      details = [format(_('The SCVMM job ended %{status}.'), status: read[:status]),
                 completion.error_details(read[:job])].reject(&:blank?).join(' ')
      fail_job!(details)
      { 'state' => 'failed', 'reason' => 'job_failed', 'error' => details }
    end

    def job_missing_state
      details = format(_('The SCVMM job %{job} is no longer on the server; the create\'s outcome cannot ' \
                         'be tracked, and the task fails rather than poll a job that is gone.'),
                       job: safe_input(:job_id))
      fail_job!(details)
      { 'state' => 'failed', 'reason' => 'job_missing', 'error' => details }
    end

    def host_missing_state(ticks)
      details = format(_('The SCVMM create job finished, but no Foreman host for the machine %{name} ' \
                         '(SCVMM id %{scvmm_id}) committed after %{ticks} checks; the machine is not ' \
                         'powered on, and the task fails rather than reconcile an orphan.'),
                       name: safe_input(:vm_name), scvmm_id: safe_input(:scvmm_id), ticks: ticks)
      fail_job!(details)
      { 'state' => 'failed', 'reason' => 'host_missing', 'error' => details }
    end

    def timed_out_state
      details = format(_('The SCVMM job %{job} did not reach a terminal state within the resource\'s ' \
                         'job wait; the task fails rather than report an indeterminate success.'),
                       job: safe_input(:job_id))
      fail_job!(details)
      { 'state' => 'timed_out', 'error' => details }
    end

    def fail_job!(details)
      written = completion.fail(input[:scvmm_id], error: details, job_id: input[:job_id])
      return if written

      refusal = ForemanHyperv::ScvmmJobCompletion::SCVMM_TERMINAL_WRITE_REFUSAL
      raise Foreman::Exception, format(_(refusal), state: 'failed')
    end

    def finish_scvmm_wait!
      task = external_task || {}
      raise Foreman::Exception, task['error'].to_s unless task['state'] == 'ready_to_finish'

      completion.finish(input[:scvmm_id],
                        job_id: input[:job_id],
                        start_after: Foreman::Cast.to_bool(input[:start_after]),
                        interfaces: input[:interfaces],
                        host_expected: Foreman::Cast.to_bool(input[:host_expected]),
                        vm_name: input[:vm_name],
                        settings: scvmm_post_create_settings)
    end

    def scvmm_post_create_settings
      payload = (input[:post_create_payload] || {}).with_indifferent_access
      {
        cloud: payload[:cloud],
        host_group: payload[:host_group],
        highly_available: payload[:highly_available],
        preferred_owners: payload[:preferred_owners],
        tpm_enabled: payload[:tpm_enabled],
        dynamic_memory_enabled: payload[:dynamic_memory_enabled],
        memory_minimum: payload[:memory_minimum],
        memory_maximum: payload[:memory_maximum],
        default_mac_pool: payload[:default_mac_pool],
        avoid_macs: payload[:avoid_macs],
        existing_adapter_ids: payload[:existing_adapter_ids]
      }.compact
    end

    def completion
      @completion ||= ForemanHyperv::ScvmmJobCompletion.new(compute_resource)
    end

    def compute_resource
      @compute_resource ||= ::ComputeResource.unscoped.find(input[:compute_resource_id])
    end

    def safe_input(key)
      ForemanHyperv::Text.sanitize(input[key])
    end
  end
end
