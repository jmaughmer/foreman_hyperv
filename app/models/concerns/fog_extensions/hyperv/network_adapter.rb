# frozen_string_literal: true

module FogExtensions
  module Hyperv
    module NetworkAdapter
      extend ActiveSupport::Concern

      # 802.1Q's bounds: a token past them refuses instead of expanding into
      # a billion-element range, and a malformed token refuses instead of
      # converting to a silent VLAN 0.
      VLAN_TOKEN = /\A\d+(?:-\d+)?\z/
      VLAN_RANGE = 1..4094
      VLAN_TOKEN_REFUSAL =
        N_('Refusing the VLAN list: %<token>s is not a range of one or two numbers between 1 and 4094')

      # One MAC reading for every path that needs one — the model's reader
      # and the association's batch rows answer identically: nil for an
      # unassigned (all-zero) or malformed MAC, else the lower-case colon
      # form. Every separator spelling (colon, hyphen, dot, bare hex)
      # normalizes; a colon-form MAC must never reach to_i(16) as if it were
      # bare hex — the string stops at the first colon and reads as zero.
      def self.normalize_mac(value)
        raw = value.to_s.strip
        return nil if raw.empty?

        hex = raw.gsub(/[:\-.]/, '').downcase
        return nil unless hex.match?(/\A[0-9a-f]{12}\z/)
        return nil if hex == '000000000000'

        hex.scan(/../).join(':')
      end

      def mac
        FogExtensions::Hyperv::NetworkAdapter.normalize_mac(mac_address)
      end

      # An operator-spoken MAC becomes a static write: fog puts a MAC on the
      # wire only when the dynamic flag is off, so the flag rides the write —
      # and an all-zero MAC means "unset": it never flips the flag. The value
      # normalizes first, so every separator spelling rides the same path.
      def mac=(m)
        normalized = FogExtensions::Hyperv::NetworkAdapter.normalize_mac(m)
        text = normalized&.delete(':')&.upcase
        self.mac_address = text || Fog::Hyperv::Compute::NetworkAdapter::NIC_FALLBACK_MAC
        self.dynamic_mac_address_enabled = false if text
        text
      end

      def vlan_operation_mode
        vlan_setting.operation_mode
      end

      def vlan_operation_mode=(mode)
        vlan_setting.operation_mode = mode
      end

      def vlan_private_mode
        return nil if vlan_setting.private_vlan_mode == :Unknown

        vlan_setting.private_vlan_mode
      end

      def vlan_private_mode=(mode)
        vlan_setting.private_vlan_mode = mode
      end

      def access_vlan_id
        return nil if (vlan_setting.access_vlan_id || 0).zero?

        vlan_setting.access_vlan_id
      end

      delegate :access_vlan_id=, to: :vlan_setting

      def native_vlan_id
        return nil if (vlan_setting.native_vlan_id || 0).zero?

        vlan_setting.native_vlan_id
      end

      delegate :native_vlan_id=, to: :vlan_setting

      def allowed_vlan_ids
        return nil unless vlan_setting.allowed_vlan_id_list&.any?

        Fog::Hyperv::Compute::NetworkAdapterVlan.render_vlan_list vlan_setting.allowed_vlan_id_list
      end

      def allowed_vlan_ids=(ids)
        ids ||= ''
        vlan_setting.allowed_vlan_id_list = parse_vlan_list(ids)
      end

      def primary_vlan_id
        return nil if (vlan_setting.primary_vlan_id || 0).zero?

        vlan_setting.primary_vlan_id
      end

      delegate :primary_vlan_id=, to: :vlan_setting

      def secondary_vlan_id
        return nil if (vlan_setting.secondary_vlan_id || 0).zero?

        vlan_setting.secondary_vlan_id
      end

      delegate :secondary_vlan_id=, to: :vlan_setting

      def secondary_vlan_ids
        return nil unless vlan_setting.secondary_vlan_id_list&.any?

        Fog::Hyperv::Compute::NetworkAdapterVlan.render_vlan_list vlan_setting.secondary_vlan_id_list
      end

      def secondary_vlan_ids=(ids)
        ids ||= ''
        vlan_setting.secondary_vlan_id_list = parse_vlan_list(ids)
      end

      def compute_attributes
        return scvmm_compute_attributes if service&.scvmm?

        attributes
          .slice(
            :id,
            :switch_id,
            # The SCVMM fabric identity rides the submission row: a bare row
            # (the form's nested attributes) carries no service, so the
            # service-gated SCVMM answer never runs for it and THIS slice is
            # the change-detect vehicle — core compares these rows against the
            # submission, so an SCVMM NIC edit is the update that schedules
            # it. A direct-mode model answers none of the keys: the slice
            # drops them there and the compact keeps that answer byte-identical.
            :vm_network_id, :vm_network_name,
            :vm_subnet_id, :vm_subnet_name,
            :logical_switch_id, :logical_switch_name,
            :port_classification_id, :port_classification_name,
            :mac_address_type, :mac_address_pool_id,
            :ipv4_address_type, :ipv4_address_pool_id,
            :ipv6_address_type, :ipv6_address_pool_id,
            :vlan_enabled, :vlan_id
          )
          .merge(
            # The form addresses the row by identity; the VLAN readers are the
            # nil-normalised truth — fog's own keys are operation_mode and
            # private_vlan_mode, so slicing them by the wire names always
            # dropped them, and set_vm_interfaces_attributes lost the mode.
            identity: id,
            vlan_operation_mode: vlan_operation_mode,
            vlan_private_mode: vlan_private_mode,
            access_vlan_id: access_vlan_id,
            native_vlan_id: native_vlan_id,
            primary_vlan_id: primary_vlan_id,
            secondary_vlan_id: secondary_vlan_id,
            secondary_vlan_ids: secondary_vlan_ids,
            allowed_vlan_ids: allowed_vlan_ids
          )
          .compact
      end

      def self.parse_vlan_list(list)
        tokens = list.is_a?(Array) ? list.map(&:to_s) : list.to_s.split(',')
        ret = []
        tokens.each do |token|
          token = token.strip
          # A trailing comma is whitespace, not intent: skip it, never zero.
          next if token.empty?

          unless token.match?(VLAN_TOKEN)
            raise ForemanHyperv::OperationRefused.new(VLAN_TOKEN_REFUSAL,
                                                      token: ForemanHyperv::Text.sanitize(token))
          end

          rstart, rend = token.split('-')
          rstart = rstart.to_i
          rend = (rend || rstart).to_i
          unless VLAN_RANGE.cover?(rstart) && VLAN_RANGE.cover?(rend) && rstart <= rend
            raise ForemanHyperv::OperationRefused.new(VLAN_TOKEN_REFUSAL,
                                                      token: ForemanHyperv::Text.sanitize(token))
          end

          ret += (rstart..rend).to_a
        end
        ret.sort.uniq
      end

      private

      # The SCVMM adapter's change-detect row: the fabric keys are the adapter's
      # identity here, and a nil is the honest "unbound" fact — compacting it would
      # hide a nil-to-bind change, leaving the edit seam's logical-switch refusal
      # unreachable. The VLAN readers ride a wire read this channel never answers.
      def scvmm_compute_attributes
        attributes
          .slice(
            :id,
            :vm_network_id, :vm_network_name,
            :vm_subnet_id, :vm_subnet_name,
            :logical_switch_id, :logical_switch_name,
            :port_classification_id, :port_classification_name,
            :mac_address_type, :mac_address_pool_id,
            :ipv4_address_type, :ipv4_address_pool_id,
            :ipv6_address_type, :ipv6_address_pool_id,
            :vlan_enabled, :vlan_id
          )
          .merge(identity: id)
      end

      def parse_vlan_list(list)
        FogExtensions::Hyperv::NetworkAdapter.parse_vlan_list(list)
      end
    end
  end
end
