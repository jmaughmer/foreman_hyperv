# frozen_string_literal: true

module ForemanHyperv
  # The SCVMM mode's entry branches, PREPENDED onto the resource so they win
  # over the class body's own methods (which sit at the per-file cap). Every
  # branch answers `super` in direct mode, so the direct paths stay
  # byte-identical; only an SCVMM resource takes the SCVMM arm. The
  # lifecycle verbs delegate to the ScvmmLifecycle/ScvmmInterfaces/
  # ScvmmNicWrites concerns; the new-machine preview builds the unsaved
  # machine core's contract answers (the placement scope stays a create
  # gate — a preview never refuses placement).
  module ScvmmEntry
    # The SCVMM server runs no Hyper-V WMI, so the connection probe is the
    # server-info read; an empty answer is a server that did not identify.
    SCVMM_NO_SERVER_REFUSAL =
      N_('%{url} did not answer as an SCVMM management server.')

    # The VMId -> SCVMM-id hint cache's lifetime: the identities are stable
    # for a machine's life, so the hint rides hours — a stale hint fog falls
    # back from (the full scan), never a wrong machine.
    SCVMM_ID_CACHE_TTL = 4.hours

    # The SCVMM connect probe: get_scvmm_server_info, never the Get-VMHost WQL
    # the direct arm dials. One light shell, read live — the fabric (the
    # expensive read) carries its own cache. A warm fabric already proved the
    # control plane answers: the probe rides only an explicit (fresh) test or
    # a cold resource.
    def connection_error(fresh: false)
      return super unless scvmm_management?
      return nil if !fresh && scvmm_fabric_warm?

      info = client.get_scvmm_server_info
      info.blank? ? format(_(SCVMM_NO_SERVER_REFUSAL), url: url) : nil
    rescue StandardError => e
      e.message
    end

    # The create/edit/destroy branches delegate to the SCVMM lifecycle
    # concern; the direct arm answers super untouched. A create or destroy
    # invalidates the power window: the snapshot predates the machine's
    # arrival or departure.
    def create_vm(attr = {})
      return super unless scvmm_management?

      result = scvmm_create_vm(attr)
      invalidate_power_window
      result
    end

    def save_vm(uuid, web_attr)
      return super unless scvmm_management?

      scvmm_save_vm(uuid, web_attr)
    end

    def destroy_vm(uuid)
      return super unless scvmm_management?

      result = scvmm_destroy_vm(uuid)
      invalidate_power_window
      result
    end

    # The new-machine preview: core's contract — the connection probe plus an
    # unsaved machine — without the direct placement gate. The SCVMM placement
    # scope (cloud xor host group, the fabric membership) is the CREATE gate's
    # (ScvmmLifecycle): the preview renders the form and never refuses
    # placement; the create enforces.
    def new_vm(attr = {})
      return super unless scvmm_management?

      scvmm_preview_vm(attr)
    end

    # The SCVMM listing is ONE shell — the central Get-SCVirtualMachine answers
    # every machine, so there is no per-node fan-out and no listing pipeline.
    # The fog servers collection answers it lazily through the dispatch (get_vm
    # rides the SCVMM listing), the shape core's vms and the stand-alone
    # direct arm answer.
    def vms(attrs = {})
      return super unless scvmm_management?

      client.servers(attrs)
    end

    # The D3 lookup (either GUID), the miss contract core expects, and the
    # route warm: the owning VMHost's FQDN lands in the cluster-route cache so
    # the data plane (the bootdisk node dial) can find the node. A live
    # ride answers before any dial — the machine may not have materialized
    # yet, and the ride knows the machine's power state without asking.
    # The status-only span (the Hosts-page badge) answers the window's
    # stand-in instead — one fleet read, never a per-VM dial storm.
    def find_vm_by_uuid(uuid)
      return super unless scvmm_management?

      ForemanHyperv::InputValidation.validate_id!(uuid)
      return ForemanHyperv::BootdiskRideMachine.new(self, uuid) if live_bootdisk_ticket(uuid)
      return ForemanHyperv::StatusMachine.new(self, uuid) if ForemanHyperv::StatusWindow.open?

      scvmm_find_vm_row(uuid)
    end

    # The SCVMM real read: the indexed single-VM lookup, never a fleet
    # scan and never a cluster route — the control plane owns the model, and
    # the ride's own steps read through here, never through a stand-in.
    def find_real_vm_by_uuid(uuid)
      return super unless scvmm_management?

      scvmm_find_vm_row(uuid)
    end

    def find_vm_for_change(uuid)
      return super unless scvmm_management?

      scvmm_find_vm_row(uuid)
    end

    private

    def scvmm_find_vm_row(uuid)
      ForemanHyperv::InputValidation.validate_id!(uuid)
      row = client.get_scvmm_vm(id: uuid, scvmm_id: cached_scvmm_id(uuid))
      scvmm_remember_ids([row])
      warm_scvmm_cluster_route(uuid, row)
      client.servers.new(row)
    rescue Fog::Errors::NotFound
      raise ActiveRecord::RecordNotFound, "No virtual machine found by id '#{uuid}'"
    end

    # The preview's shape: validate the input's shape, resolve the firmware
    # merge, then core's own two steps — the connection probe (the SCVMM arm
    # dials get_scvmm_server_info, never WQL) and the unsaved machine from the
    # instance defaults. A failed probe answers nil, the contract's answer.
    def scvmm_preview_vm(attr)
      ForemanHyperv::InputValidation.validate_hash!(attr, context: :vm)
      attr = attr.to_hash.deep_symbolize_keys if attr.respond_to?(:to_hash)
      apply_firmware_attributes(attr)
      attr.delete :id
      test_connection
      return nil if errors.any?

      vm = client.servers.new(vm_instance_defaults.merge(attr))
      scvmm_preview_children(vm, attr)
      vm
    end

    # The NIC/disk children materialize from the nested attributes exactly as
    # the direct arm's preview does, so a stored compute attribute set
    # round-trips through the compute-profile form's rows.
    def scvmm_preview_children(vm, attr)
      interfaces = nested_attributes_for :interfaces, attr[:interfaces_attributes]
      vm.network_adapters =
        interfaces.map { |iface| scvmm_preview_child(Fog::Hyperv::Compute::NetworkAdapter, vm, iface) }
      volumes = nested_attributes_for :volumes, attr[:volumes_attributes]
      vm.hard_drives =
        volumes.map { |volume| scvmm_preview_child(Fog::Hyperv::Compute::HardDrive, vm, volume) }
    end

    def scvmm_preview_child(klass, vm, row)
      row.delete :id
      compute = row[:compute_attributes] || row
      klass.new(service: vm.service, vm: vm).tap do |child|
        compute.select { |_, value| value.present? }.each do |key, value|
          child.send(:"#{key}=", value) if child.respond_to?(:"#{key}=")
        end
      end
    end

    # Best-effort: a fabric that cannot be read leaves the machine's own
    # HostName as the route — a name the node dial re-resolves — never a raise.
    def warm_scvmm_cluster_route(uuid, row)
      host_name = row[:computer_name].to_s
      return if host_name.empty?

      cache_cluster_route(uuid, scvmm_owner_fqdn(host_name))
    end

    # The route's FQDN reads the WARM hosts section only: a find inside a
    # power-status span must never pay a cold fabric read — the machine's own
    # HostName answers when the cache is cold (the node dial re-resolves it).
    def scvmm_owner_fqdn(host_name)
      host = scvmm_warm_hosts.find { |h| h[:computer_name].to_s.casecmp(host_name).zero? }
      host&.fetch(:fqdn, nil).presence || host_name
    rescue StandardError
      host_name
    end

    def scvmm_warm_hosts
      data = scvmm_fabric_group_read(:fast)&.fetch(:data) || {}
      data[:hosts] || []
    rescue StandardError
      []
    end

    # The VMId -> SCVMM-id hint cache: every read that names both identities
    # fills it (the power window's fleet read fills the whole fleet in one
    # pass); every VM-targeted lookup passes the hint, so fog resolves through
    # the indexed -ID fast path instead of the full scan.
    def scvmm_remember_ids(rows)
      entries = Array(rows).filter_map do |row|
        next unless row.is_a?(Hash)

        vmid = row[:id].to_s.strip.downcase
        scvmm_id = row[:scvmm_id].to_s.strip
        next if vmid.empty? || scvmm_id.empty?

        [scvmm_id_cache_key(vmid), scvmm_id]
      end
      return if entries.empty?

      entries.each { |key, value| Rails.cache.write(key, value, expires_in: SCVMM_ID_CACHE_TTL) }
    end

    # Both identities of a machine, for every verb that targets it. The SCVMM
    # ID lets fog use an indexed lookup instead of listing every VM.
    def scvmm_vm_ref(vm)
      { id: scvmm_wire_id(vm), scvmm_id: vm.scvmm_id.presence }
    end

    def cached_scvmm_id(vmid)
      Rails.cache.read(scvmm_id_cache_key(vmid.to_s.downcase))
    end

    # The hint dies with the machine: a destroyed VMId must never ride a
    # later lookup's request.
    def forget_scvmm_id(vmid)
      Rails.cache.delete(scvmm_id_cache_key(vmid.to_s.downcase))
    end

    def scvmm_id_cache_key(vmid)
      "foreman_hyperv/scvmm-id/#{id}/#{connection_fingerprint}/#{vmid}"
    end
  end
end
