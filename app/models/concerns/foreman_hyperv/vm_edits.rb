# frozen_string_literal: true

module ForemanHyperv
  # The edit path: core's save_vm verb applied key by key to the machine,
  # and the change-detect core asks before it schedules an update at all.
  module VMEdits
    def direct_save_vm(uuid, web_attr)
      ForemanHyperv::InputValidation.validate_id!(uuid)
      attr = web_attr.deep_symbolize_keys
      ForemanHyperv::InputValidation.validate_hash!(attr, context: :vm)
      normalize_memory_size_units!(attr)
      # Placement strings the submission names must be hypervisor members.
      validate_placement!(attr)
      attr.delete :start

      # Completeness is decided on the merged whole; writes only for named keys.
      vm = find_vm_for_change(uuid)
      merged = vm.attributes.merge(attr)

      validate_vm(merged)
      validate_interfaces(merged)
      refuse_bad_vlan_lists(merged)
      validate_volumes(merged)

      vm.processor_count = merged[:processor_count].to_i if attr.key?(:processor_count)
      vm.notes = merged[:notes].presence if attr.key?(:notes)
      assign_direct_vm_options(vm, attr, merged)
      vm.memory_startup = merged[:memory_startup].to_i if attr.key?(:memory_startup)
      if attr.key?(:dynamic_memory_enabled)
        vm.dynamic_memory_enabled = Foreman::Cast.to_bool(merged[:dynamic_memory_enabled])
      end
      # min/max are dynamic memory's own settings: an edit naming them IS a
      # dynamic-memory edit even when it does not repeat the flag, and the
      # machine's current answer decides whether they mean anything at all.
      if vm.dynamic_memory_enabled
        flag_named = attr.key?(:dynamic_memory_enabled)
        vm.memory_minimum = merged[:memory_minimum].to_i if flag_named || attr.key?(:memory_minimum)
        vm.memory_maximum = merged[:memory_maximum].to_i if flag_named || attr.key?(:memory_maximum)
      end
      apply_tpm_attribute(vm, merged) if tpm_edit_asked?(vm, attr)
      if merged[:foreman_firmware].present? && attr.key?(:foreman_firmware)
        # The generation of an existing VM can not be changed, only its secure boot setting
        apply_firmware_attributes(merged, set_generation: false)
        vm.secure_boot_enabled = merged[:secure_boot_enabled]
      elsif attr.key?(:secure_boot_enabled)
        # A raw-API edit naming Secure Boot without the firmware selector writes
        # the flag directly; the machine's generation still has the last word.
        vm.secure_boot_enabled = merged[:secure_boot_enabled]
      end

      update_interfaces(vm, merged) if attr.key?(:interfaces_attributes)
      update_volumes(vm, merged) if attr.key?(:volumes_attributes)
      vm.save if vm.dirty?
      # After the save, so that a refused save does not leave these changed.
      apply_preferred_owners(vm, attr[:preferred_owners]) if attr.key?(:preferred_owners)
      apply_auto_failback(vm, attr[:auto_failback]) if attr.key?(:auto_failback)
      vm
    end

    # The TPM guard: an edit naming the flag on a UEFI machine. false's
    # presence is false in ActiveSupport — gating the write on presence would
    # silently skip the disable the caller explicitly asked for.
    def tpm_edit_asked?(vm, attr)
      vm.generation == :UEFI && attr.key?(:tpm_enabled) && !attr[:tpm_enabled].nil? && attr[:tpm_enabled] != ''
    end

    def assign_direct_vm_options(vm, attr, merged)
      if attr.key?(:automatic_start_action) && vm.respond_to?(:automatic_start_action=)
        vm.automatic_start_action = merged[:automatic_start_action].presence
      end
      if attr.key?(:automatic_stop_action) && vm.respond_to?(:automatic_stop_action=)
        vm.automatic_stop_action = merged[:automatic_stop_action].presence
      end
      return unless attr.key?(:expose_virtualization_extensions) && vm.respond_to?(:expose_virtualization_extensions=)

      vm.expose_virtualization_extensions = Foreman::Cast.to_bool(merged[:expose_virtualization_extensions])
    end

    # An unchanged ask writes nothing: the security save is its own wire call,
    # and an edit that repeats the machine's answer must not pay it — nor mint
    # a key protector the machine already holds.
    def apply_tpm_attribute(vm, merged)
      security = vm.security
      requested = Foreman::Cast.to_bool(merged[:tpm_enabled])
      return if security.tpm_enabled == requested

      security.tpm_enabled = requested
      security.change_key_protector :new if requested && security.key_protector.nil?
      security.save
    end

    def update_required?(old_attrs, new_attrs)
      old_cmp = old_attrs.deep_symbolize_keys
      new_cmp = new_attrs.deep_symbolize_keys
      normalize_memory_size_units!(old_cmp)
      normalize_memory_size_units!(new_cmp)
      normalize_volume_size_units!(old_cmp[:volumes_attributes])
      normalize_volume_size_units!(new_cmp[:volumes_attributes])
      return true if structural_change?(new_cmp)

      # The submission's MAC vocabulary is :registered_mac; the VM-side row
      # answers :mac — the fold makes a MAC-only edit diff.
      fold_registered_macs!(new_cmp[:interfaces_attributes])
      return true if dynamic_adapter_to_fix?(old_cmp[:interfaces_attributes], new_cmp[:interfaces_attributes])

      deep_update_required = proc do |path, old, new|
        old.merge(new) do |k, old_v, new_v|
          k_path = path + [k]
          old_v, new_v = normalize_diff_pair(k, old_v, new_v)
          if old_v.is_a?(Hash) && new_v.is_a?(Hash)
            deep_update_required.call(k_path, old_v, new_v)
          elsif old_v.to_s != new_v.to_s
            log_compute_update_diff(k_path, old_v, new_v)
            return true
          end
          new_v
        end
      end
      deep_update_required.call([], old_cmp, new_cmp)

      false
    end

    def normalize_diff_pair(key, old_v, new_v)
      case key
      when :allowed_vlan_ids, :secondary_vlan_ids
        [normalize_vlan_diff_list(old_v), normalize_vlan_diff_list(new_v)]
      when :tpm_enabled
        [Foreman::Cast.to_bool(old_v), Foreman::Cast.to_bool(new_v)]
      when :preferred_owners
        # A multiple select always submits one blank entry as well.
        [Array(old_v).reject(&:blank?), Array(new_v).reject(&:blank?)]
      else
        [old_v, new_v]
      end
    end

    def normalize_vlan_diff_list(value)
      Fog::Hyperv::Compute::NetworkAdapterVlan.render_vlan_list(
        FogExtensions::Hyperv::NetworkAdapter.parse_vlan_list(value.to_s)
      )
    end

    def log_compute_update_diff(path, old_v, new_v)
      Rails.logger.debug do
        "Scheduling compute instance update because #{path.join('.')} " \
          "changed it's value from '#{old_v}' (#{old_v.class}) " \
          "to '#{new_v}' (#{new_v.class})"
      end
    end

    # The structural edits: a removed or a new volume/interface schedules the
    # update on its own — the deep diff never sees a removal's old row.
    def structural_change?(new_cmp)
      new_cmp[:volumes_attributes]&.each_value do |hdd|
        if hdd[:id].present? && row_removal?(hdd)
          Rails.logger.debug 'Scheduling compute instance update because a volume was removed'
          return true
        elsif hdd[:id].blank? && !row_removal?(hdd)
          Rails.logger.debug 'Scheduling compute instance update because a new volume was added'
          return true
        end
      end
      new_cmp[:interfaces_attributes]&.each_value do |iface|
        if row_removal?(iface) && (iface[:id].presence || (iface[:compute_attributes] || iface)[:identity].presence)
          Rails.logger.debug 'Scheduling compute instance update because an interface was removed'
          return true
        elsif iface[:id].blank? && !row_removal?(iface)
          Rails.logger.debug 'Scheduling compute instance update because a new interface was added'
          return true
        end
      end
      false
    end

    # A Dynamic SCVMM adapter whose MAC Foreman knows needs a save to become Static,
    # even when the address itself is already right.
    def dynamic_adapter_to_fix?(old_rows, new_rows)
      adapters = (old_rows || {}).values.filter_map { |row| row[:compute_attributes] }
      dynamic = adapters.select { |adapter| adapter[:mac_address_type].to_s.casecmp?('dynamic') }
                        .map { |adapter| adapter[:identity].to_s.downcase }
      (new_rows || {}).values.any? do |row|
        row[:mac].present? && dynamic.include?((row[:compute_attributes] || row)[:identity].to_s.downcase)
      end
    end

    # The form names the address :registered_mac, the machine :mac. Put it on :mac, so that only
    # a real change is seen; a blank one adds nothing.
    def fold_registered_macs!(rows)
      rows&.each_value do |iface|
        next unless iface.is_a?(Hash)

        asked = [iface.dig(:compute_attributes, :mac_address), iface[:mac_address], iface[:registered_mac],
                 iface[:stored_mac]]
                .filter_map { |value| FogExtensions::Hyperv::NetworkAdapter.normalize_mac(value) }.first
        iface[:mac] = FogExtensions::Hyperv::NetworkAdapter.normalize_mac(iface[:mac]) || asked
        iface.delete(:mac) if iface[:mac].nil?
      end
    end
  end
end
