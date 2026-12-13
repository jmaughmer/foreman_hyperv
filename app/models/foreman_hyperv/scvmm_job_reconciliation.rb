# frozen_string_literal: true

module ForemanHyperv
  # The job wait's post-job work, split from the lifecycle's create arms: the
  # reconcile that corrects the host's identity to the materialized VMId, the
  # readiness marker the bootdisk pull waits on, the job's own error detail,
  # and the finisher that runs the deferred grants and power-on. The action
  # polls; this answers what completion means.
  module ScvmmJobReconciliation
    extend ActiveSupport::Concern

    # The finish-ready marker: the bootdisk pull waits on it instead of
    # racing the job wait — it fails fast on 'failed' and proceeds on 'ready'.
    SCVMM_FINISH_READY_PREFIX = 'foreman_hyperv/scvmm-finish-ready/'
    SCVMM_FINISH_READY_TTL = 1.hour

    SCVMM_HOST_COMMIT_ATTEMPTS = 5
    SCVMM_HOST_COMMIT_INTERVAL = 1

    # The two-way answer map's refusals: a tracked job with no machine, or a
    # create that answered neither. Nothing was torn down — the server's state
    # is the operator's to check.
    INDETERMINATE_REFUSAL =
      N_('The SCVMM create ended indeterminate: the job %<job>s is tracked but no virtual ' \
         'machine has materialized. Nothing was torn down — the job\'s outcome is the operator\'s to check.')
    INDETERMINATE_NO_JOB_REFUSAL =
      N_('The SCVMM create ended indeterminate: the create answered neither a virtual machine nor ' \
         'a job to track. Nothing was torn down — the SCVMM server\'s state is the operator\'s to check.')

    # A host create whose committed row never appears does not power an orphan
    # the task fails naming the machine, and the operator owns the rest.
    HOST_MISSING_REFUSAL =
      N_('The SCVMM create job finished, but no Foreman host for the machine %<name>s ' \
         '(SCVMM id %<scvmm_id>s) could be found to reconcile its identity and network. ' \
         'The machine was not powered on; the job\'s outcome and the host record are ' \
         'the operator\'s to check.')

    # The finisher (the action calls it across objects, so it is public): the
    # machine's identity reconciles to its materialized VMId, the deferred
    # grants and NIC map land, and the deferred power-on runs when asked.
    def scvmm_finish_job_wait(scvmm_id, start_after:, interfaces:, host_expected:, vm_name:)
      row = client.get_scvmm_vm(id: scvmm_id)
      host = scvmm_reconcile_host_uuid(row, host_expected: host_expected, vm_name: vm_name)
      server = client.servers.new(row)
      scvmm_materialize_created_nics(server, Array(interfaces).map(&:deep_symbolize_keys))
      scvmm_reconcile_host_nics(host, server)
      client.start_scvmm_vm(id: row[:id].presence || scvmm_id) if start_after
      row[:id].presence || scvmm_id
    end

    # The safety net: the host's uuid is corrected when the
    # reconciled row disagrees with it. The machine was created through
    # SCVMM; its VMId is the identity every later read rides. A host create
    # that reconciles to no row refuses before any grant or power-on.
    def scvmm_reconcile_host_uuid(row, host_expected:, vm_name:)
      vmid = row[:id].presence
      return nil unless vmid

      host = scvmm_find_committed_host(vmid, row[:scvmm_id].to_s)
      if host.nil?
        if host_expected
          raise Foreman::Exception,
                format(_(HOST_MISSING_REFUSAL), name: ForemanHyperv::Text.sanitize(vm_name),
                                                scvmm_id: ForemanHyperv::Text.sanitize(row[:scvmm_id]))
        end

        logger.warn "Hyperv #{name}: no committed host matched #{ForemanHyperv::Text.sanitize(vmid)} " \
                    'after SCVMM job wait; UUID/NIC reconciliation skipped'
        return nil
      end
      # The ride's ticket is keyed by the frozen SCVMM id; the reconciled VMId
      # is the identity every later lookup arrives under.
      write_bootdisk_alias(vmid, row[:scvmm_id]) if row[:scvmm_id].present?
      return host if host.uuid.to_s.casecmp(vmid.to_s).zero?

      # Surgical: the uuid joins the materialized identity, validations have no say.
      host.update_column(:uuid, vmid) # rubocop:disable Rails/SkipsModelValidations -- the identity correction
      logger.info "Hyperv #{name}: reconciled a machine's uuid to its materialized VMId after the job wait"
      host
    end

    # Bounded retry: the host row can commit after a fast job's completion read.
    # The identities are case-insensitive GUIDs — the wire answers them in its
    # own casing and the row stores Foreman's — so LOWER(uuid) IN matches both
    # sides, and a blank identity is no candidate at all.
    def scvmm_find_committed_host(vmid, scvmm_id)
      candidates = scvmm_host_uuid_candidates(vmid, scvmm_id)
      return nil if candidates.empty?

      SCVMM_HOST_COMMIT_ATTEMPTS.times do |attempt|
        host = scvmm_find_host_by_uuid(candidates)
        return host if host
        break if attempt + 1 >= SCVMM_HOST_COMMIT_ATTEMPTS

        sleep SCVMM_HOST_COMMIT_INTERVAL
      end
      nil
    end

    # The wait's own host check (public — the action calls it across objects):
    # the host row's uuid is the SCVMM id until the finisher corrects it, so
    # the poll asks by that identity.
    def scvmm_host_for_wait(scvmm_id)
      candidates = scvmm_host_uuid_candidates(nil, scvmm_id)
      return nil if candidates.empty?

      scvmm_find_host_by_uuid(candidates)
    end

    # The query rides ONE where (the suites' host stubs answer a single call):
    # the tenant scope and the case-insensitive identity list together.
    def scvmm_find_host_by_uuid(candidates)
      Host::Managed.where('compute_resource_id = ? AND LOWER(uuid) IN (?)', id, candidates).first
    end

    def scvmm_host_uuid_candidates(*identities)
      identities.filter_map { |value| value.to_s.strip.downcase.presence }
    end

    # The finish-ready marker's key and reads.
    def scvmm_finish_ready_key(scvmm_id)
      "#{SCVMM_FINISH_READY_PREFIX}#{id}/#{scvmm_id.to_s.downcase}"
    end

    def scvmm_finish_read_ready(scvmm_id)
      Rails.cache.read(scvmm_finish_ready_key(scvmm_id))
    end

    def scvmm_finish_write_ready(scvmm_id, vm_id:)
      # String keys: the marker is read with string access, and string keys
      # survive every cache store (memory holds the object as-is; file/redis
      # round-trip through a serializer that stringifies keys).
      Rails.cache.write(scvmm_finish_ready_key(scvmm_id), { 'vm_id' => vm_id, 'state' => 'ready' },
                        expires_in: SCVMM_FINISH_READY_TTL)
    end

    def scvmm_finish_write_failed(scvmm_id, error:)
      Rails.cache.write(scvmm_finish_ready_key(scvmm_id), { 'state' => 'failed', 'error' => error },
                        expires_in: SCVMM_FINISH_READY_TTL)
    end

    # The job's own account of its failure: the error fields the wire
    # surfaced, sanitized and capped — the operator reads them in the task,
    # never a raw PowerShell trace.
    def scvmm_job_error_details(job)
      return '' unless job.is_a?(Hash)

      parts = [job[:error_code].presence && "code #{job[:error_code]}",
               job[:error_message].presence,
               job[:recommended_action].presence && "recommended: #{job[:recommended_action]}"]
      ForemanHyperv::Text.sanitize(parts.compact.join('; ').truncate(500))
    end

    private

    # The wait's scheduling: the deadline rides the resource's configured job
    # wait, and a host create says so — the wait reconciles against the host's
    # committed row, while a bare resource create has none to wait for. The
    # chosen cloud rides the post-create payload: the create rates with it but
    # cannot assign it (no New-SCVirtualMachine set carries -Cloud), so the
    # finisher's Set- step does the assignment.
    # rubocop:disable-next Metrics/ParameterLists -- the wait's frozen input vocabulary names each field
    def scvmm_schedule_job_wait(row, job, start, interfaces, host_expected, cloud)
      ForemanTasks.async_task(
        ForemanHyperv::ScvmmJobWait,
        compute_resource_id: id, job_id: job[:id], scvmm_id: row[:scvmm_id].presence || row[:id],
        vm_name: row[:name], deadline_at: Time.now.to_i + effective_scvmm_job_timeout,
        host_expected: host_expected, start_after: start, interfaces: interfaces,
        post_create_payload: { cloud: cloud.presence }
      )
    end

    def scvmm_indeterminate_create(job)
      message = job ? format(_(INDETERMINATE_REFUSAL), job: job[:id]) : format(_(INDETERMINATE_NO_JOB_REFUSAL))
      raise StrandIndeterminate, message
    end
  end
end
