# frozen_string_literal: true

require 'resolv'

module ForemanHyperv
  # Shared parsing and lookup for operator-supplied node maps.
  module NodeMap
    module_function

    def normalize_key(node_name)
      node_name.to_s.strip.downcase.delete_suffix('.')
    end

    def parse(text)
      text.to_s.each_line.filter_map do |line|
        next if line.strip.empty?

        node, value = line.split('=', 2)
        next if node.nil? || value.nil? || node.strip.empty? || value.strip.empty?

        [normalize_key(node), value.strip]
      end.to_h
    end

    # Strict: a CIDR string or an out-of-range octet is not an address.
    def plain_ipv4?(value)
      Resolv::IPv4::Regex.match?(value.to_s)
    end

    def ip_literal?(value)
      text = value.to_s
      Resolv::IPv4::Regex.match?(text) ||
        Resolv::IPv6::Regex.match?(text) ||
        (text.start_with?('[') && text.end_with?(']'))
    end

    def lookup(map, node_name, short_label_fallback: false)
      return nil if map.blank? || node_name.blank?

      asked = normalize_key(node_name)
      return nil if asked.empty?
      return map[asked] if map.key?(asked)
      return nil unless short_label_fallback && !ip_literal?(asked)

      asked_label = asked.split('.').first
      matches = map.filter_map do |key, value|
        [key, value] if !ip_literal?(key) && key.split('.').first == asked_label
      end
      matches.size == 1 ? matches.first.last : nil
    end
  end
end
