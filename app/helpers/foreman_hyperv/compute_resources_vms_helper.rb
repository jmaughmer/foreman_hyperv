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
  end
end
