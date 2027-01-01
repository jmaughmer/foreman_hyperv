# frozen_string_literal: true

module ForemanHyperv
  module ComputeResourcesVmsHelper
    def hyperv_networks(compute_resource)
      compute_resource.switches(nil).map do |sw|
        [sw.id, "#{sw.name}#{" (#{sw.switch_type})" if sw.switch_type}"]
      end
    end

    # One memory row: the attribute's own answer, human-sized, blank when the
    # attribute is absent (a fog attribute that dials nothing never raises).
    def hyperv_memory_prop(vm, method)
      content_tag :tr do
        label = content_tag(:td) { _(method.to_s.humanize) }
        value = vm.respond_to?(method) ? vm.public_send(method) : nil
        label += content_tag(:td) { value && number_to_human_size(value) }
        label
      end
    end

    # The storage dropdown's label: the domain's name plus free space /
    # capacity when the row names both (the SCVMM CSVs and the cluster volumes
    # do; a bare root or a degraded read answers the name alone). The option's
    # value always stays the raw name/root — the label is display only.
    def hyperv_storage_domain_label(domain)
      name = domain.respond_to?(:name) ? domain.name : domain
      free = domain.respond_to?(:freespace) ? domain.freespace.to_i : 0
      cap = domain.respond_to?(:capacity) ? domain.capacity.to_i : 0
      return name.to_s unless free.positive? && cap.positive?

      "#{name} (#{number_to_human_size(free)} free / #{number_to_human_size(cap)})"
    end

    def hyperv_boot_devices
      devices = Fog::Hyperv::BOOT_DEVICE_ENUM_VALUES.dup
      devices.delete :IDE
      devices.delete :LegacyNetworkAdapter
      devices.map do |dev|
        name = dev.to_s
        name = _('Network Adapter') if dev == :NetworkAdapter
        name = _('DVD') if dev == :CD
        name = _('Floppy (Only for BIOS)') if dev == :Floppy
        [dev, name]
      end
    end

    def hyperv_vlan_modes
      Fog::Hyperv::Compute::NetworkAdapterVlan::VLAN_OPERATION_MODE.map { |mode| [mode, mode] }
    end

    def hyperv_private_vlan_modes
      Fog::Hyperv::Compute::NetworkAdapterVlan::PRIVATE_VLAN_MODE.reject { |mode| mode == :Unknown }.map { |mode| [mode, mode] }
    end

    def hyperv_byte_size_unit(bytes)
      num = bytes.to_i
      return 'GB' unless num.positive?

      if (num % 1.terabyte).zero?
        'TB'
      elsif (num % 1.gigabyte).zero?
        'GB'
      else
        'MB'
      end
    end

    def hyperv_byte_size_value(bytes)
      return nil if bytes.blank?

      num = bytes.to_i
      return nil unless num.positive?

      multiplier = FogExtensions::Hyperv::HardDrive::SIZE_UNIT_MULTIPLIERS.fetch(hyperv_byte_size_unit(num))
      return num / multiplier if (num % multiplier).zero?

      (num.to_f / multiplier).round(2)
    end
  end
end
