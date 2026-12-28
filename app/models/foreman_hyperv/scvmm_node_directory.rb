# frozen_string_literal: true

module ForemanHyperv
  # The name of a node as the SCVMM fabric gives it. Without one it refuses: the SCVMM server has no
  # cluster read to ask instead.
  class ScvmmNodeDirectory
    UNADDRESSED_REFUSAL =
      N_('Refusing to address cluster node %{node}: the SCVMM fabric names ' \
         'no host for it (no FQDN, no computer name), and the SCVMM server ' \
         'answers no cluster network-interface read to fall back on. A ' \
         'hyperv_node_overrides entry naming the node carries the data ' \
         'plane there. No node operation was attempted.')

    def self.names?(row, asked)
      return false if asked.empty?

      %i[computer_name name fqdn].any? { |key| label_matches?(row[key], asked) }
    end

    # The host row a name means. The same full name wins over a host of another domain with
    # the same short name.
    def self.host_row(rows, name)
      asked = NodeMap.normalize_key(name)
      return if asked.empty?

      exact = rows.find do |row|
        row.values_at(:fqdn, :computer_name, :name).any? { |value| NodeMap.normalize_key(value) == asked }
      end
      exact || rows.find { |row| names?(row, asked) }
    end

    # Short-name fallback excludes IPv4 literals so "192" never matches.
    def self.label_matches?(value, asked)
      value = value.to_s.strip.downcase
      return false if value.empty?
      return value == asked if NodeMap.plain_ipv4?(value) || NodeMap.plain_ipv4?(asked)

      value == asked || value.split('.').first == asked.split('.').first
    end
    private_class_method :label_matches?

    def initialize(compute_resource)
      @resource = compute_resource
    end

    def address(node)
      asked = node.to_s.strip.downcase
      host = @resource.scvmm_hosts.find { |row| self.class.names?(row, asked) } || {}
      host.values_at(:fqdn, :computer_name).map { |value| value.to_s.strip }.find(&:present?) ||
        raise(ForemanHyperv::OperationRefused.new(UNADDRESSED_REFUSAL, node: ForemanHyperv::Text.sanitize(node)))
    end
  end
end
