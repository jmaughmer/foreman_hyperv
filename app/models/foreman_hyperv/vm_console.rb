# frozen_string_literal: true

module ForemanHyperv
  # Resolves a machine's owner to a console endpoint and builds its descriptor.
  module VMConsole
    extend ActiveSupport::Concern

    CONSOLE_PORT = ForemanHyperv::ConsoleDescriptor::DEFAULT_PORT
    DISPLAY_TYPE = ForemanHyperv::ConsoleDescriptor::DISPLAY_TYPE

    CONSOLE_NOT_RUNNING_REFUSAL = N_('Console is only available for a running virtual machine.')
    CONSOLE_MISSING_VM_ID_REFUSAL =
      N_('Console is not available because the virtual machine has no Hyper-V VM ID yet.')
    CONSOLE_NO_OWNER_REFUSAL =
      N_('Console is not available because the owning Hyper-V host could not be determined.')
    CONSOLE_INVALID_HOST_REFUSAL =
      N_('Refusing to build a console descriptor: %{host} is not a usable host name or IP address.')
    CONSOLE_INVALID_PORT_REFUSAL =
      N_('Refusing to build a console descriptor: %{port} is not a valid TCP port (1-65535).')

    included do
      validates :display_type, inclusion: { in: [DISPLAY_TYPE], message: N_('not supported by this compute resource') }
      validate :hyperv_console_overrides_shape
    end

    def display_type
      attrs[:display].presence || DISPLAY_TYPE
    end

    def display_type=(type)
      attrs[:display] = type.to_s.strip.downcase.presence
    end

    def hyperv_console_overrides
      attrs[:hyperv_console_overrides]
    end

    def hyperv_console_overrides=(value)
      attrs[:hyperv_console_overrides] = value.to_s.presence
    end

    def console(uuid)
      vm = find_vm_by_uuid(uuid)
      raise ForemanHyperv::OperationRefused, CONSOLE_NOT_RUNNING_REFUSAL unless vm.ready?
      raise ForemanHyperv::OperationRefused, CONSOLE_MISSING_VM_ID_REFUSAL if vm.id.blank?

      ForemanHyperv::InputValidation.validate_id!(vm.id)
      host, port = console_target(vm)
      ForemanHyperv::ConsoleDescriptor.new(name: vm.name, vm_id: vm.id, host: host, port: port).to_h
    end

    private

    def hyperv_console_overrides_shape
      validate_node_map_shape(:hyperv_console_overrides)
    end

    def console_override_map
      ForemanHyperv::NodeMap.parse(hyperv_console_overrides)
    end

    def console_override(node_name)
      ForemanHyperv::NodeMap.lookup(console_override_map, node_name, short_label_fallback: true)
    end

    def console_target(vm)
      owner = reading_node(vm).to_s.strip
      raise ForemanHyperv::OperationRefused, CONSOLE_NO_OWNER_REFUSAL if owner.empty?

      raw_host, raw_port = resolve_console_address(vm, owner)
      validate_console_target(raw_host, raw_port)
    end

    def resolve_console_address(vm, owner)
      override = console_override(owner)
      return Fog::Hyperv::Utils::HostInput.split_host_port(override) if override
      return resolve_scvmm_console_address(owner) if scvmm_management?

      resolve_direct_console_address(vm, owner)
    end

    def resolve_scvmm_console_address(owner)
      override = node_override(owner)
      return [Fog::Hyperv::Utils::HostInput.split_host_port(override).first, nil] if override

      row = scvmm_console_host_row(owner)
      return [row[:fqdn].to_s.strip, nil] if row && row[:fqdn].to_s.strip.present?

      [owner, nil]
    end

    def scvmm_console_host_row(owner)
      hosts = if @scvmm_fabric.is_a?(Hash) && @scvmm_fabric[:hosts].is_a?(Array)
                @scvmm_fabric[:hosts]
              else
                scvmm_fabric_group_read(:fast)&.dig(:data, :hosts)
              end
      normalized = ForemanHyperv::NodeMap.normalize_key(owner)
      Array(hosts).find { |row| scvmm_host_row_names?(row, normalized) }
    end

    def resolve_direct_console_address(vm, owner)
      if endpoint_host_name.present? && (standalone_endpoint_vm?(vm) || endpoint_serves_node?(owner))
        return [endpoint_host_name, nil]
      end

      override = node_override(owner)
      return [Fog::Hyperv::Utils::HostInput.split_host_port(override).first, nil] if override

      [discover_node_address(owner), nil]
    end

    def standalone_endpoint_vm?(vm)
      !(vm.respond_to?(:clustered?) && vm.clustered?) && vm.respond_to?(:service) && vm.service.equal?(client)
    end

    def validate_console_target(raw_host, raw_port)
      host = raw_host.to_s.strip.delete_suffix('.')
      host = "[#{host}]" if Resolv::IPv6::Regex.match?(host)
      unless ForemanHyperv::TransportSettings::NODE_OVERRIDE_HOST.match?(host)
        raise ForemanHyperv::OperationRefused.new(CONSOLE_INVALID_HOST_REFUSAL, host: sanitize_text(raw_host.to_s))
      end

      port = console_port(raw_port)
      [host, port]
    end

    def console_port(raw_port)
      return CONSOLE_PORT if raw_port.nil?

      valid = ForemanHyperv::TransportSettings::NODE_OVERRIDE_PORT.match?(raw_port.to_s) &&
              raw_port.to_i.between?(1, 65_535)
      return raw_port.to_i if valid

      raise ForemanHyperv::OperationRefused.new(CONSOLE_INVALID_PORT_REFUSAL, port: sanitize_text(raw_port.to_s))
    end
  end
end
