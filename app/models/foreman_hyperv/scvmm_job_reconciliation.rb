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

    # The failed step's own account rides the refusal — sanitized and capped,
    # never a raw PowerShell trace; the marker says 'failed' so a pull stops.
    SCVMM_FINISH_INCOMPLETE_REFUSAL =
      N_('The SCVMM post-create finish did not complete: %<details>s. Whatever succeeded ' \
         'before the failed step is already on the machine; the host\'s edit or the VMM ' \
         'console finishes the rest.')

    # The finisher (the action calls it across objects, so it is public): the
    # identity reconciles BEFORE any write (no orphan power-on), then ONE
    # finish call lands every deferred write, maps the verified adapters onto
    # the host's NICs, and powers on when asked.
    # rubocop:disable-next Metrics/ParameterLists -- the action's frozen call names each field
    def scvmm_finish_job_wait(scvmm_id, start_after:, interfaces:, host_expected:, vm_name:, settings: {})
      row = client.get_scvmm_vm(id: scvmm_id)
      host = scvmm_reconcile_host_uuid(row, host_expected: host_expected, vm_name: vm_name)
      result = client.finish_scvmm_vm(**scvmm_finish_payload(row, scvmm_id, interfaces, settings))
      # The finish answer names both identities for the materialized machine:
      # the hint cache fills from it like every other read that does.
      scvmm_remember_ids([result[:vm]])
      scvmm_refuse_incomplete_finish!(scvmm_id, result)
      scvmm_reconcile_host_nics(host, result)
      vm_id = result.dig(:vm, :id).presence || row[:id].presence || scvmm_id
      client.start_scvmm_vm(id: vm_id, scvmm_id: scvmm_id) if start_after
      vm_id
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
    # post-create settings ride the payload: the chosen cloud rates but cannot
    # be assigned by the create (no New-SCVirtualMachine set carries -Cloud),
    # and the HA ask + preferred owners ride the finisher's Set- step — the
    # wire carries them only there.
    # rubocop:disable-next Metrics/ParameterLists -- the wait's frozen input vocabulary names each field
    def scvmm_schedule_job_wait(row, job, start, interfaces, host_expected, attr)
      ForemanTasks.async_task(
        ForemanHyperv::ScvmmJobWait,
        compute_resource_id: id, job_id: job[:id], scvmm_id: row[:scvmm_id].presence || row[:id],
        vm_name: row[:name], deadline_at: Time.now.to_i + effective_scvmm_job_timeout,
        host_expected: host_expected, start_after: start, interfaces: interfaces,
        post_create_payload: scvmm_post_create_payload(attr)
      )
    end

    # The post-create settings the create could not assign, in the finish
    # payload's own key shape; an absent ask rides no key at all.
    def scvmm_post_create_payload(attr)
      {
        cloud: attr[:cloud_id].presence,
        highly_available: scvmm_tri_state(attr[:highly_available]),
        preferred_owners: scvmm_owner_list(attr[:preferred_owners]).presence
      }.compact
    end

    # The finisher's ONE payload: the machine's two identities, Foreman's
    # known MACs, the ordered adapter rows (composed children: MAC ask, pool,
    # VLAN, IP family), and the post-create settings (the cloud the create
    # rated with, the HA ask, the ordered preferred owners).
    def scvmm_finish_payload(row, scvmm_id, interfaces, settings)
      {
        id: row[:id].presence || scvmm_id,
        scvmm_id: row[:scvmm_id].presence || scvmm_id,
        network_adapters: scvmm_finish_adapter_rows(interfaces),
        avoid_macs: scvmm_foreman_known_macs
      }.merge(settings.compact)
    end

    def scvmm_finish_adapter_rows(interfaces)
      rows = Array(interfaces).map(&:deep_symbolize_keys)
      scvmm_compose_nic_children(rows).each_with_index.map do |(child, position), index|
        compute = scvmm_nic_compute(rows[position])
        {
          index: index,
          mac_address: child[:mac_address],
          mac_address_pool: child[:mac_address_pool],
          vlan_id: child[:vlan_id],
          ipv4_address_pool: compute[:ipv4_address_pool_id].presence,
          ip_address: compute[:ip].presence,
          ipv6_address_pool: compute[:ipv6_address_pool_id].presence,
          ip6_address: compute[:ip6].presence
        }.compact
      end
    end

    def scvmm_refuse_incomplete_finish!(scvmm_id, result)
      return if result[:completed]

      details = scvmm_finish_failure_details(result)
      logger.warn "Hyperv #{name}: the SCVMM post-create finish did not complete: #{details}"
      scvmm_finish_write_failed(scvmm_id, error: details)
      raise Foreman::Exception, format(_(SCVMM_FINISH_INCOMPLETE_REFUSAL), details: details)
    end

    def scvmm_finish_failure_details(result)
      step = Array(result[:steps]).find { |entry| entry[:result].to_s == 'failed' }
      return 'the finisher reported an incomplete run with no failed step named' unless step

      label = step[:target].presence ? "#{step[:name]} (#{step[:target]})" : step[:name]
      ForemanHyperv::Text.sanitize("#{label}: #{step[:message]}".truncate(500))
    end

    def scvmm_indeterminate_create(job)
      message = job ? format(_(INDETERMINATE_REFUSAL), job: job[:id]) : format(_(INDETERMINATE_NO_JOB_REFUSAL))
      raise StrandIndeterminate, message
    end
  end
end
