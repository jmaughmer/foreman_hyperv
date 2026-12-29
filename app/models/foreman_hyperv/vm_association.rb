# frozen_string_literal: true

module ForemanHyperv
  # Finds the Foreman host of a listed machine by its MACs. The adapters are read once per node.
  # nil is never part of the query, because it would match every host without a MAC.
  module VMAssociation
    # Core calls this per listed machine. The memo is an instance variable:
    # core builds the resource per request, so it never outlives the walk.
    def associated_host(vm)
      macs = associate_macs_for(vm)
      return nil if macs.empty?

      associate_by('mac', macs)
    end

    private

    # The MACs of one machine. When the read of its node failed this is nil, and the machine is
    # read by itself.
    def associate_macs_for(vm)
      node = vm.computer_name.to_s.downcase
      by_node = (@associate_macs_by_node ||= {})
      by_node[node] = node_adapter_macs(vm) unless by_node.key?(node)
      macs = by_node[node]
      return vm.network_adapters.filter_map(&:mac) if macs.nil?

      macs[vm.id.to_s.downcase] || []
    end

    # The MACs of every machine on the node. Adapters of the host itself have an all-zero id and
    # match nothing. A failed read warns and answers nil.
    def node_adapter_macs(vm)
      return scvmm_node_adapter_macs if scvmm_management?

      raw = vm.service.get_vm_network_adapter(all: true, computer_name: vm.computer_name,
                                              _return_fields: %i[vm_id mac_address])
      macs_by_machine(raw)
    rescue StandardError => e
      Rails.logger.warn "Hyper-V adapter batch for node #{vm.computer_name} of cluster #{name} " \
                        "could not be read: #{e.class}: #{e.message.to_s.lines.first.to_s.strip}"
      nil
    end

    # The MACs of every SCVMM machine in one read, by the Hyper-V id: a machine that is not
    # placed yet has none and is left out. A failed read is remembered too, so it is not repeated
    # per machine.
    def scvmm_node_adapter_macs
      return @scvmm_node_adapter_macs if instance_variable_defined?(:@scvmm_node_adapter_macs)

      @scvmm_node_adapter_macs = begin
        raw = client.get_scvmm_vm_network_adapters
        macs_by_machine(raw)
      rescue StandardError => e
        Rails.logger.warn('The SCVMM adapter batch could not be read: ' \
                          "#{e.class}: #{e.message.to_s.lines.first.to_s.strip}")
        nil
      end
    end

    # MAC addresses by machine id. One adapter comes back as a bare Hash.
    def macs_by_machine(raw)
      rows = raw.is_a?(Array) ? raw : [raw].compact
      rows.each_with_object({}) do |row, grouped|
        next unless row.is_a?(Hash) && row[:vm_id].present?

        mac = FogExtensions::Hyperv::NetworkAdapter.normalize_mac(row[:mac_address])
        next if mac.nil?

        (grouped[row[:vm_id].to_s.downcase] ||= []) << mac
      end
    end
  end
end
