# frozen_string_literal: true

module ForemanHyperv
  # VM attribute builders called by core and forms: constructors, defaults, attribute projection, nested setters.
  module VMAttributes
    MEMORY_BOUNDS_REFUSAL =
      N_('Dynamic memory needs the startup memory between its minimum and maximum (%{minimum} MB .. ' \
         '%{maximum} MB); the machine\'s startup memory is %{startup} MB. Nothing was changed.')

    DEFAULT_VOLUME_SIZE = 32
    DEFAULT_VOLUME_SIZE_UNIT = 'GB'
    MEMORY_SIZE_KEYS = %i[memory_startup memory_minimum memory_maximum].freeze

    def new_interface(attr = {})
      ForemanHyperv::InputValidation.validate_hash!(attr, context: :nic)
      Fog::Hyperv::Compute::NetworkAdapter.new attr
    end

    def new_volume(attr = {})
      ForemanHyperv::InputValidation.validate_hash!(attr, context: :hdd)
      attr = attr.to_hash.deep_symbolize_keys if attr.respond_to?(:to_hash)
      basename = attr.delete(:basename) { 'Disk' }
      size = attr.delete(:size)
      size_value = attr.delete(:size_value)
      size_unit = attr.delete(:size_unit)
      size_unit = default_volume_size_unit if size_unit.blank?
      size = volume_size_to_bytes(size_value, size_unit) if size.blank? && size_value.present?
      size = default_volume_size_bytes if size.blank?
      attr[:disk_type] = 'Dynamic' if attr[:disk_type].blank?

      # SCVMM disk rows pre-fill first-disk shape (bus 0, lun 0, name from file); explicit values win.
      if scvmm_management?
        attr[:name] = basename if attr[:name].blank?
        attr[:bus] = 0 if attr[:bus].blank?
        attr[:lun] = 0 if attr[:lun].blank?
        attr[:size] = size
      end

      vhd = client.vhds.new({ basename: basename, size: size }.compact)
      drive = Fog::Hyperv::Compute::HardDrive.new vhd: vhd, **attr
      drive.size_unit = size_unit if size_unit.present?
      drive
    end

    def default_volume_size_unit
      raw = defined?(Setting) ? Setting[:hyperv_default_volume_size_unit] : nil
      unit = raw.to_s.strip.upcase
      FogExtensions::Hyperv::HardDrive::SIZE_UNITS.include?(unit) ? unit : DEFAULT_VOLUME_SIZE_UNIT
    rescue StandardError
      DEFAULT_VOLUME_SIZE_UNIT
    end

    def default_volume_size_bytes
      raw = defined?(Setting) ? Setting[:hyperv_default_volume_size].to_i : 0
      value = raw.positive? ? raw : DEFAULT_VOLUME_SIZE
      value * FogExtensions::Hyperv::HardDrive::SIZE_UNIT_MULTIPLIERS.fetch(default_volume_size_unit)
    rescue StandardError
      DEFAULT_VOLUME_SIZE * FogExtensions::Hyperv::HardDrive::SIZE_UNIT_MULTIPLIERS.fetch(DEFAULT_VOLUME_SIZE_UNIT)
    end

    def vm_instance_defaults
      super.merge(
        generation: 2,
        memory_startup: 1024.megabytes,
        processor_count: 1,
        interfaces: [new_interface]
      )
    end

    # Core's host_interfaces_attrs omits nic.mac, so user-typed MACs would never reach create_vm.
    def host_interfaces_attrs(host)
      host.interfaces.select(&:physical?).each.with_index.each_with_object({}) do |(nic, index), hash|
        attrs = nic.compute_attributes.merge(ip: nic.ip, ip6: nic.ip6)
        attrs[scvmm_management? ? :registered_mac : :mac] = nic.mac if nic.mac.present?
        hash[index.to_s] = attrs
      end
    end

    def vm_compute_attributes(vm)
      # Hydrate collections once so change detection sees current disks and NICs.
      vm.load_display_summary!
      attr = super.slice(
        :computer_name, :name, :generation,
        :dynamic_memory_enabled,
        :highly_available, :host_cluster_name,
        :memory_maximum, :memory_minimum, :memory_startup,
        :notes, :processor_count,
        :automatic_start_action, :automatic_stop_action, :expose_virtualization_extensions,
        :volumes_attributes, :interfaces_attributes
      )
      attr[:foreman_firmware] = vm.foreman_firmware_type
      attr[:tpm_enabled] = vm.tpm_enabled
      attr[:boot_device] = vm.boot_device if vm.instance_variable_get(:@boot_device).present?
      # nil means the role did not say; the SCVMM form has no failback field.
      registration = scvmm_management? ? nil : vm_registration(vm, with_owners: true)
      attr[:auto_failback] = registration.auto_failback if registration&.state == :clustered
      # The folder that SCVMM chose, for the locked field of the edit form.
      attr[:placement_path] = vm.path if scvmm_management? && vm.path.present?
      # SCVMM reads owners from the machine's own row; the cluster role listing is the direct mechanism.
      owners = scvmm_management? ? vm.preferred_owners : cluster_preferred_owners_for(vm)
      attr[:preferred_owners] = owners if owners

      attr
    end

    def set_vm_volumes_attributes(vm, vm_attrs)
      volumes = vm.hard_drives || []
      vm_attrs[:volumes_attributes] = volumes.each_with_index.to_h do |volume, index|
        [index.to_s, volume.compute_attributes]
      end
      vm_attrs
    end

    def set_vm_interfaces_attributes(vm, vm_attrs)
      interfaces = vm.interfaces || []
      vm_attrs[:interfaces_attributes] = interfaces.each_with_index.to_h do |interface, index|
        # The same nesting as a submitted form, because the two are compared.
        row = { compute_attributes: interface.compute_attributes }
        row[:mac] = FogExtensions::Hyperv::NetworkAdapter.normalize_mac(interface.mac_address)
        [index.to_s, row]
      end
      vm_attrs
    end

    protected

    def normalize_memory_size_units!(attr)
      return attr unless attr.respond_to?(:key?)

      MEMORY_SIZE_KEYS.each do |field|
        val = attr.delete(:"#{field}_value")
        unit = attr.delete(:"#{field}_unit")
        next if val.blank?

        attr[field] = volume_size_to_bytes(val, unit)
      end
      attr
    end

    def validate_vm(attr, new: false)
      raise Foreman::Exception, _('VM lacks generation') if new && attr[:generation].blank?
      raise Foreman::Exception, _('VM lacks memory') unless attr[:memory_startup].to_i.positive?
      raise Foreman::Exception, _('VM lacks CPUs') unless attr[:processor_count].to_i.positive?

      return unless Foreman::Cast.to_bool(attr[:dynamic_memory_enabled])
      raise Foreman::Exception, _('VM lacks memory minimum') unless attr[:memory_minimum].to_i.positive?
      raise Foreman::Exception, _('VM lacks memory maximum') unless attr[:memory_maximum].to_i.positive?

      refuse_memory_out_of_bounds!(attr[:memory_startup], attr[:memory_minimum], attr[:memory_maximum])
    end

    # Hyper-V and SCVMM both refuse a startup memory outside the limits, after other changes are already made.
    def refuse_memory_out_of_bounds!(startup, minimum, maximum)
      startup, minimum, maximum = [startup, minimum, maximum].map { |bytes| bytes.to_i / 1.megabyte }
      return if startup.between?(minimum, maximum)

      raise ForemanHyperv::OperationRefused,
            format(_(MEMORY_BOUNDS_REFUSAL), minimum: minimum, maximum: maximum, startup: startup)
    end
  end
end
