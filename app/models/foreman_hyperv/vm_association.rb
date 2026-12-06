# frozen_string_literal: true

module ForemanHyperv
  # Matching a listed machine to a Foreman host, the way core's Associate VMs
  # asks: by the adapters' MACs. The walk answers one machine at a time, so
  # the adapter reads are batched per node — one shell for every adapter on
  # the machine's node — and a nil MAC never reaches the query: an
  # unassigned (all-zero) adapter answers nil, and a nil element would bind
  # any host whose primary interface has no MAC.
  module VmAssociation
    # Core calls this per listed machine. The memo is an instance variable:
    # core builds the resource per request, so it never outlives the walk.
    def associated_host(vm)
      macs = associate_macs_for(vm)
      return nil if macs.empty?

      associate_by('mac', macs)
    end

    private

    # The MACs one machine can be matched on, keyed by node — on a cluster
    # each node's rows were read by that node's client, and the batch rides
    # the machine's own. A node whose batch failed answers nil: the
    # per-machine read then covers that node, and the batch is never re-run
    # per machine.
    def associate_macs_for(vm)
      node = vm.computer_name.to_s.downcase
      by_node = (@associate_macs_by_node ||= {})
      by_node[node] = node_adapter_macs(vm) unless by_node.key?(node)
      macs = by_node[node]
      return vm.network_adapters.filter_map(&:mac) if macs.nil?

      macs[vm.id.to_s.downcase] || []
    end

    # Every adapter on the machine's node in one read, grouped by machine id
    # (downcased — the cluster reports GUIDs upper-case). A bare Hash is one
    # machine's single adapter; Array() on it would pair its keys. -All also
    # answers the management-OS adapters (an all-zero machine id): they never
    # match a listed machine. A batch that raises warns and answers nil — the
    # per-machine read then covers the node.
    def node_adapter_macs(vm)
      raw = vm.service.get_vm_network_adapter(all: true, computer_name: vm.computer_name,
                                              _return_fields: %i[vm_id mac_address])
      rows = raw.is_a?(Array) ? raw : [raw].compact
      rows.each_with_object({}) do |row, grouped|
        next unless row.is_a?(Hash) && row[:vm_id].present?

        mac = FogExtensions::Hyperv::NetworkAdapter.normalize_mac(row[:mac_address])
        next if mac.nil?

        (grouped[row[:vm_id].to_s.downcase] ||= []) << mac
      end
    rescue StandardError => e
      Rails.logger.warn "Hyper-V adapter batch for node #{vm.computer_name} of cluster #{name} " \
                        "could not be read: #{e.class}: #{e.message.to_s.lines.first.to_s.strip}"
      nil
    end
  end
end
