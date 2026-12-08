# frozen_string_literal: true

module ForemanHyperv
  # The SCVMM mode's entry branches, PREPENDED onto the resource so they win
  # over the class body's own methods (which sit at the per-file cap). Every
  # branch answers `super` in direct mode, so the direct paths stay
  # byte-identical; only an SCVMM resource takes the SCVMM arm. The read-only
  # lifecycle refusals lift when Phase 4 wires the create/destroy flows.
  module ScvmmEntry
    # The SCVMM server runs no Hyper-V WMI, so the connection probe is the
    # server-info read; an empty answer is a server that did not identify.
    SCVMM_NO_SERVER_REFUSAL =
      N_('%<url>s did not answer as an SCVMM management server.')

    SCVMM_LIFECYCLE_REFUSAL =
      N_('Creating, destroying, or editing virtual machines through an SCVMM-managed ' \
         'compute resource is not supported yet: the SCVMM control plane currently ' \
         'reads — connect test, VM listing, and fabric — and the lifecycle verbs are ' \
         'not wired. Nothing was asked of the SCVMM server, and nothing was created, ' \
         'destroyed, or changed.')

    # SCVMM adds the image capability: VM templates and hardware profiles are
    # the image surface the control plane provisions from.
    def capabilities
      return super unless scvmm_management?

      %i[build bootdisk image]
    end

    # The SCVMM connect probe: get_scvmm_server_info, never the Get-VMHost WQL
    # the direct arm dials. One light shell, read live — the fabric (the
    # expensive read) carries its own cache.
    def connection_error(fresh: false)
      return super unless scvmm_management?

      info = client.get_scvmm_server_info
      info.blank? ? format(_(SCVMM_NO_SERVER_REFUSAL), url: url) : nil
    rescue StandardError => e
      e.message
    end

    def create_vm(attr = {})
      return super unless scvmm_management?

      raise ForemanHyperv::OperationRefused, SCVMM_LIFECYCLE_REFUSAL
    end

    def destroy_vm(uuid)
      return super unless scvmm_management?

      raise ForemanHyperv::OperationRefused, SCVMM_LIFECYCLE_REFUSAL
    end

    def new_vm(attr = {})
      return super unless scvmm_management?

      raise ForemanHyperv::OperationRefused, SCVMM_LIFECYCLE_REFUSAL
    end

    # The SCVMM listing is ONE shell — the central Get-SCVirtualMachine answers
    # every machine, so there is no per-node fan-out and no listing pipeline.
    def vms(attrs = {})
      return super unless scvmm_management?

      client.get_scvmm_vm.map { |row| client.servers.new(row) }
    end

    # The D3 lookup (either GUID), the miss contract core expects, and the
    # route warm: the owning VMHost's FQDN lands in the cluster-route cache so
    # the data plane (Phase 5's bootdisk node dial) can find the node.
    def find_vm_by_uuid(uuid)
      return super unless scvmm_management?

      ForemanHyperv::InputValidation.validate_id!(uuid)
      row = client.get_scvmm_vm(id: uuid)
      warm_scvmm_cluster_route(uuid, row)
      client.servers.new(row)
    rescue Fog::Errors::NotFound
      raise ActiveRecord::RecordNotFound, "No virtual machine found by id '#{uuid}'"
    end

    private

    # Best-effort: a fabric that cannot be read leaves the machine's own
    # HostName as the route — a name the node dial re-resolves — never a raise.
    def warm_scvmm_cluster_route(uuid, row)
      host_name = row[:computer_name].to_s
      return if host_name.empty?

      cache_cluster_route(uuid, scvmm_owner_fqdn(host_name))
    end

    def scvmm_owner_fqdn(host_name)
      host = scvmm_hosts.find { |h| h[:computer_name].to_s.casecmp(host_name).zero? }
      host&.fetch(:fqdn, nil).presence || host_name
    rescue StandardError
      host_name
    end
  end
end
