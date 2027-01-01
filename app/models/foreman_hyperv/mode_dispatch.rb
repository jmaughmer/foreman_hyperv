# frozen_string_literal: true

module ForemanHyperv
  # The one place that chooses between direct Hyper-V and SCVMM. A method here names both of its
  # implementations and nothing else defines the public name, so the order of the includes of the
  # resource does not matter.
  module ModeDispatch
    include ForemanHyperv::ImageProvisioning

    def connection_error(fresh: false)
      scvmm_management? ? scvmm_connection_error(fresh: fresh) : direct_connection_error(fresh: fresh)
    end

    def vms(attrs = {})
      scvmm_management? ? scvmm_vms(attrs) : direct_vms(attrs)
    end

    def new_vm(attr = {})
      scvmm_management? ? scvmm_preview_vm(attr) : direct_new_vm(attr)
    end

    def create_vm(attr = {})
      return direct_create_vm(attr) unless scvmm_management?

      scvmm_create_vm(attr).tap { invalidate_power_window }
    end

    def save_vm(uuid, web_attr)
      scvmm_management? ? scvmm_save_vm(uuid, web_attr) : direct_save_vm(uuid, web_attr)
    end

    def destroy_vm(uuid)
      return direct_destroy_vm(uuid) unless scvmm_management?

      scvmm_destroy_vm(uuid).tap { invalidate_power_window }
    end

    def find_vm_by_uuid(uuid)
      scvmm_management? ? scvmm_find_vm_by_uuid(uuid) : direct_find_vm_by_uuid(uuid)
    end

    # Direct host read used by bootdisk steps and proxies, bypassing stand-ins.
    def find_real_vm_by_uuid(uuid)
      scvmm_management? ? scvmm_find_vm_row(uuid) : direct_find_real_vm_by_uuid(uuid)
    end

    # Always reads the real machine before mutations.
    def find_vm_for_change(uuid)
      scvmm_management? ? scvmm_find_vm_row(uuid) : direct_find_vm_for_change(uuid)
    end

    def available_clusters
      scvmm_management? ? scvmm_available_clusters : direct_available_clusters
    end

    def available_resource_pools(_cluster_id = nil)
      []
    end

    # SCVMM answers the VM networks of the whole fabric.
    def available_networks(cluster_id = nil)
      scvmm_management? ? scvmm_available_networks(cluster_id) : direct_available_networks(cluster_id)
    end

    def available_storage_domains(cluster_id = nil)
      scvmm_management? ? scvmm_available_storage_domains(cluster_id) : direct_available_storage_domains(cluster_id)
    end

    def storage_domain(name)
      scvmm_management? ? scvmm_storage_domain(name) : direct_storage_domain(name)
    end

    # The machine of a boot disk transfer, refused unless it exists and is off.
    def bootdisk_ride_check!(vm_id, job_id: nil)
      return direct_bootdisk_ride_check!(vm_id) unless scvmm_management?

      scvmm_bootdisk_ride_check!(vm_id, job_id: job_id)
    end

    # Whether the wait before a transfer has ended, as plain values for the task that waits.
    def bootdisk_wait_state(ticket_key, claim_token, last)
      return scvmm_bootdisk_wait_state(ticket_key, claim_token, last) if scvmm_management?

      direct_bootdisk_wait_state(ticket_key, claim_token, last)
    end

    # Storage roots formatted as domain rows (option value stays the root path).
    def bootdisk_storage_choices
      scvmm_management? ? scvmm_bootdisk_storage_choices : direct_bootdisk_storage_choices
    end

    private

    def storage_roots
      scvmm_management? ? scvmm_storage_roots : direct_storage_roots
    end

    # The boot disk always travels over a direct client of the owning node.
    def bootdisk_node_client(server)
      scvmm_management? ? client_for_node(reading_node(server)) : direct_bootdisk_node_client(server)
    end

    def bootdisk_placement_root!(server, step, phase, roots)
      return scvmm_hosting_root!(server, step, phase) if scvmm_management?

      direct_bootdisk_placement_root!(server, step, phase, roots)
    end
  end
end
