# frozen_string_literal: true

module ForemanHyperv
  # The SCVMM side of the resource, prepended so that it wins over the class; every method calls super in direct mode.
  module ScvmmEntry
    SCVMM_NO_SERVER_REFUSAL =
      N_('%{url} did not answer as an SCVMM management server.')

    # Stable identities make the hint cache long-lived; fog falls back from a stale hint.
    SCVMM_ID_CACHE_TTL = 4.hours

    def connection_error(fresh: false)
      return super unless scvmm_management?
      return nil if !fresh && scvmm_fabric_warm?

      info = client.get_scvmm_server_info
      info.blank? ? format(_(SCVMM_NO_SERVER_REFUSAL), url: url) : nil
    rescue StandardError => e
      e.message
    end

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

    def new_vm(attr = {})
      return super unless scvmm_management?

      scvmm_preview_vm(attr)
    end

    def vms(attrs = {})
      return super unless scvmm_management?

      client.servers(attrs)
    end

    # A running bootdisk transfer answers first; the Hosts page reads the power window's cache.
    def find_vm_by_uuid(uuid)
      return super unless scvmm_management?

      ForemanHyperv::InputValidation.validate_id!(uuid)
      machine = bootdisk_ride.machine_proxy(uuid)
      return machine if machine
      return ForemanHyperv::StatusMachine.new(self, uuid) if ForemanHyperv::StatusWindow.open?

      scvmm_find_vm_row(uuid)
    end

    def find_real_vm_by_uuid(uuid)
      return super unless scvmm_management?

      scvmm_find_vm_row(uuid)
    end

    def find_vm_for_change(uuid)
      return super unless scvmm_management?

      scvmm_find_vm_row(uuid)
    end

    def scvmm_remember_ids(rows)
      entries = Array(rows).filter_map do |row|
        next unless row.is_a?(Hash)

        vmid = row[:id].to_s.strip.downcase
        scvmm_id = row[:scvmm_id].to_s.strip
        next if vmid.empty? || scvmm_id.empty?

        [scvmm_id_cache_key(vmid), scvmm_id]
      end
      return if entries.empty?

      Rails.cache.write_multi(entries.to_h, expires_in: SCVMM_ID_CACHE_TTL)
    end

    private

    # The indexed single-VM lookup, never a fleet scan; the control plane owns the model.
    def scvmm_find_vm_row(uuid)
      ForemanHyperv::InputValidation.validate_id!(uuid)
      row = client.get_scvmm_vm(id: uuid, scvmm_id: cached_scvmm_id(uuid))
      scvmm_remember_ids([row])
      warm_scvmm_cluster_route(uuid, row)
      client.servers.new(row)
    rescue Fog::Errors::NotFound
      raise ActiveRecord::RecordNotFound, "No virtual machine found by id '#{uuid}'"
    end

    def scvmm_preview_vm(attr)
      ForemanHyperv::InputValidation.validate_hash!(attr, context: :vm)
      attr = attr.to_hash.deep_symbolize_keys if attr.respond_to?(:to_hash)
      apply_firmware_attributes(attr)
      attr.delete :id
      test_connection
      return nil if errors.any?

      vm = client.servers.new(vm_instance_defaults.merge(attr))
      preview_children(vm, attr)
      vm
    end

    def preview_children(vm, attr)
      interfaces = nested_attributes_for :interfaces, attr[:interfaces_attributes]
      vm.network_adapters =
        interfaces.map { |iface| preview_child(Fog::Hyperv::Compute::NetworkAdapter, vm, iface) }
      volumes = nested_attributes_for :volumes, attr[:volumes_attributes]
      vm.hard_drives =
        volumes.map { |volume| preview_child(Fog::Hyperv::Compute::HardDrive, vm, volume) }
    end

    def preview_child(klass, vm, row)
      row.delete :id
      compute = row[:compute_attributes] || row
      klass.new(service: vm.service, vm: vm).tap do |child|
        compute.select { |_, value| value.present? }.each do |key, value|
          child.send(:"#{key}=", value) if child.respond_to?(:"#{key}=")
        end
      end
    end

    # A cold or failed fabric read must not raise on a machine lookup.
    def warm_scvmm_cluster_route(uuid, row)
      host_name = row[:computer_name].to_s
      return if host_name.empty?

      cache_cluster_route(uuid, scvmm_owner_fqdn(host_name))
    end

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

    def scvmm_vm_ref(vm)
      { id: scvmm_wire_id(vm), scvmm_id: vm.scvmm_id.presence }
    end

    def cached_scvmm_id(vmid)
      Rails.cache.read(scvmm_id_cache_key(vmid.to_s.downcase))
    end

    def forget_scvmm_id(vmid)
      Rails.cache.delete(scvmm_id_cache_key(vmid.to_s.downcase))
    end

    def scvmm_id_cache_key(vmid)
      "foreman_hyperv/scvmm-id/#{id}/#{connection_fingerprint}/#{vmid}"
    end
  end
end
