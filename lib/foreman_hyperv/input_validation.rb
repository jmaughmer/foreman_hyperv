# frozen_string_literal: true

# The GUID pattern anchors to the same constant fog's Servers#get tests.
require 'fog/hyperv/constants'

module ForemanHyperv
  # The structural gate in front of fog-hyperv, run at the entry of every
  # method that takes user text. Quoting lives at the wire boundary, so this
  # gate curates only SHAPE whose violation changes meaning: id shapes, the
  # resource-owned keys, and the fixed key lists the send() dispatch needs.
  # Refusal, never sanitisation; the message names the field, never echoes the value.
  module InputValidation
    # A value accepted here is exactly a value fog's Servers#get takes down its id branch.
    GUID_PATTERN = /\A#{Fog::Hyperv::GUID}\z/i

    # Keys whose value addresses a machine or switch on the wire; GUID-shaped
    # only. The SCVMM fabric references join: fog resolves them name-or-GUID,
    # the plugin's gate is stricter — the form answers ids from the fabric API.
    # The create-time references (template, hardware profile, storage
    # classification, guest OS profile) ride the same GUID-only contract.
    GUID_KEYS = %i[
      vm_id switch_id
      cloud_id host_group_id
      vm_template_id hardware_profile_id storage_classification_id guest_os_profile_id
      vm_network_id vm_subnet_id logical_switch_id port_classification_id
      mac_address_pool_id ipv4_address_pool_id ipv6_address_pool_id
    ].freeze

    # Device identities inside a GUID-addressed machine, round-tripped from the
    # endpoint's or the DB's own answers: GUID, numeric row id, or Microsoft: WMI path.
    DEVICE_ID_KEYS = %i[id identity].freeze
    WMI_DEVICE_PATH = /\AMicrosoft:#{Fog::Hyperv::GUID}(?:\\(?:#{Fog::Hyperv::GUID}|\d+|[A-Z]))*\z/i
    DB_ROW_ID = /\A\d+\z/

    # Fog's own create target and connection: this resource owns them, a value here is refused.
    FORBIDDEN_VM_KEYS = %i[path service].freeze

    # The send() fixpoint: fog's writable attributes, the plugin accessors, and form traffic.
    # The SCVMM fabric attributes ride the NIC list: an SCVMM adapter is
    # attached through VM Network / VM Subnet / Logical Switch / Port
    # Classification and its addresses come from the MAC / Static IP pools.
    NIC_KEYS = %i[
      _destroy _delete id identity mac mac_address registered_mac stored_mac name switch_name switch_id
      ip ip6
      identifier domain_id subnet_id managed primary provision execution
      tag attached_to
      is_legacy is_management_os connected dynamic_mac_address_enabled
      mac_address_spoofing dhcp_guard router_guard allow_teaming
      compute_attributes
      vlan_operation_mode vlan_private_mode access_vlan_id native_vlan_id
      primary_vlan_id secondary_vlan_id secondary_vlan_ids allowed_vlan_ids
      vm_network_id vm_network_name vm_subnet_id vm_subnet_name
      logical_switch_id logical_switch_name port_classification_id port_classification_name
      mac_address_type mac_address_pool_id
      ipv4_address_type ipv4_address_pool_id ipv4_addresses
      ipv6_address_type ipv6_address_pool_id ipv6_addresses
      vlan_enabled vlan_id
    ].freeze

    # The disk keys: fog HardDrive attributes, plugin accessors, the form's structural keys, datastore.
    # The SCVMM disk shape (bus, lun) and its storage classification join.
    HDD_KEYS = %i[
      _destroy _delete id identity name basename size size_bytes path datastore
      controller_number controller_type maximum_iops minimum_iops
      bus lun storage_classification_id
    ].freeze

    CONTEXT_KEYS = { nic: NIC_KEYS, hdd: HDD_KEYS }.freeze

    VM_CHILD_CONTEXTS = { interfaces_attributes: :nic, volumes_attributes: :hdd }.freeze
    # Rails/Foreman nested-attributes JS keys new rows "new_<timestamp>" (or
    # "new_<template>"); a child block wearing one is still the child block.
    INDEXED_KEY = /\A(?:\d+|new_[A-Za-z0-9_]+)\z/

    class << self
      def guid?(value)
        !!(value.to_s =~ GUID_PATTERN)
      end

      def validate_id!(value)
        return if value.present? && guid?(value)

        raise ForemanHyperv::UnsafeIdentifier,
              _('A virtual machine must be addressed by the GUID Hyper-V gave it; nothing was asked ' \
                'of the host with this identifier')
      end

      def validate_hash!(attrs = nil, context: :vm, **keyword_attrs)
        raise unsafe(:attributes) if attrs && keyword_attrs.any?

        attrs = keyword_attrs if attrs.nil?
        attrs = attrs.to_hash if attrs.respond_to?(:to_hash)
        raise unsafe(:attributes) unless attrs.is_a?(Hash)

        walk(attrs.deep_symbolize_keys, context: context)
      end

      private

      def walk(hash, context:)
        hash.each do |key, value|
          next if value.nil?

          check_key!(key, value, context: context)
          check_value!(key, value, context: context)
        end
      end

      def check_key!(key, value, context:)
        if GUID_KEYS.include?(key)
          validate_id!(value) if value.present?
          return
        end

        if DEVICE_ID_KEYS.include?(key) && value.present?
          text = value.to_s
          return if text.match?(GUID_PATTERN) || text.match?(WMI_DEVICE_PATH) || text.match?(DB_ROW_ID)

          raise ForemanHyperv::UnsafeIdentifier,
                _('A device identifier must be the GUID, the Microsoft: device path, or the form row ' \
                  'id the endpoint reported; nothing was asked of the machine with this identifier')
        end

        if context == :vm
          raise unsafe(key) if FORBIDDEN_VM_KEYS.include?(key) && value.present?

          return
        end

        return if context == :generic

        raise unsafe(key) unless CONTEXT_KEYS.fetch(context).include?(key)
      end

      def check_value!(key, value, context:)
        case value
        when Hash
          check_hash!(key, value, context: context)
        when Array
          value.each { |item| check_value!(key, item, context: context) }
        end
      end

      def check_hash!(key, value, context:)
        child = child_context(key, context)
        if CONTEXT_KEYS.key?(child) && indexed_collection?(value)
          value.each_value do |item|
            check_hash!(key, item, context: context) if item.is_a?(Hash)
          end
          return
        end

        # The entry's deep_symbolize_keys already descended into this subtree.
        walk(value, context: child)
      end

      def indexed_collection?(hash)
        hash.any? && hash.keys.all? { |k| k.to_s.match?(INDEXED_KEY) }
      end

      def child_context(key, context)
        return VM_CHILD_CONTEXTS.fetch(key, :generic) if context == :vm
        return :nic if context == :nic && key == :compute_attributes

        :generic
      end

      def unsafe(key)
        # Echo the field back only when it is a bare word: anything else could smuggle a log line.
        field = key.to_s
        field = 'an unrecognised field' unless field.match?(/\A[A-Za-z0-9_]+\z/)
        message = _('Refusing to send this to the Hyper-V host: the value for ' \
                    '\'%{field}\' is not text that field is allowed to carry')

        ForemanHyperv::UnsafeIdentifier.new(message, field: ForemanHyperv::Text.sanitize(field))
      end
    end
  end
end
