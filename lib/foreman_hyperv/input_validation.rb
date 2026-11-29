# frozen_string_literal: true

# The GUID pattern anchors to the same constant fog's Servers#get tests.
require 'fog/hyperv/constants'

module ForemanHyperv
  # The structural gate in front of fog-hyperv, run at the entry of every
  # method that takes user text. Quoting lives at the wire boundary: fog
  # interpolates user text into its PowerShell scripts only through its
  # quoted-literal utility, so this gate stopped curating characters — an
  # allowlist beside a quoter refused honest values (an IPv4 in a NIC row, a
  # WMI device path on edit, a UNC boot-disk shelf) while the injection it
  # feared was already escaped. What still refuses is SHAPE whose violation
  # changes meaning:
  #
  #   * a machine or switch is addressed by GUID and nothing else, so "the
  #     plugin accepts this id" and "fog looks it up by id" cannot drift;
  #   * a device id round-tripped from the endpoint's or the DB's own answers
  #     keeps one of the shapes those answers take; script text is forged;
  #   * keys that would override how this resource uses fog carry no value on
  #     a machine hash;
  #   * NIC, disk and DVD hashes are dispatched with send(), so their keys
  #     stay on a fixed list.
  #
  # Refusal, never sanitisation: the message names the field but never echoes
  # the attacker-chosen value. The placement strings are additionally
  # membership-checked against the endpoint's own unfiltered reads, in Ruby —
  # Hyperv#validate_placement! owns that; a user string never enters a read.
  module InputValidation
    # Anchored on fog's own constant with \A..\z: a value accepted here is
    # exactly a value fog's Servers#get takes down its id branch, and a
    # trailing newline plus a payload does not slip this anchor.
    GUID_PATTERN = /\A#{Fog::Hyperv::GUID}\z/i

    # Keys whose value addresses a MACHINE or a SWITCH on the wire and is
    # accepted only GUID-shaped, wherever it appears.
    GUID_KEYS = %i[vm_id switch_id].freeze

    # Keys whose value identifies a DEVICE INSIDE an already-GUID-addressed
    # machine, which the edit form round-trips from what the endpoint and the
    # DB report. They select nothing on the wire, but still ride to
    # interpolation sinks, so only the reported shapes pass: a GUID, a numeric
    # row id, or a Microsoft:-prefixed WMI path of GUID, controller-number or
    # drive-letter segments. Names, script text and traversal stay refused.
    DEVICE_ID_KEYS = %i[id identity].freeze
    WMI_DEVICE_PATH = /\AMicrosoft:#{Fog::Hyperv::GUID}(?:\\(?:#{Fog::Hyperv::GUID}|\d+|[A-Z]))*\z/i
    DB_ROW_ID = /\A\d+\z/

    # Keys a machine hash must never carry a value under: path is fog's own
    # create target and only this resource sets it; service would replace the
    # fog connection itself. computer_name is membership-checked at the
    # machine level and absent from the device key lists entirely — the node
    # a device lives on is a placement decision, never a device field.
    FORBIDDEN_VM_KEYS = %i[path service].freeze

    # The key lists the send() dispatch needs as its fixpoint: the fog
    # model's writable attributes, the plugin's accessors over them, and the
    # form traffic that names nothing Hyper-V is asked to do — core merges
    # ip/ip6 onto every physical NIC, and the edit form submits each NIC's
    # full row because the attributes merge copies interfaces_attributes
    # wholesale. update_interfaces picks its own keys, but send() finds a
    # setter for any key that has one — the list, not respond_to?, is the guard.
    NIC_KEYS = %i[
      _destroy _delete id identity mac mac_address name switch_name switch_id
      ip ip6
      identifier domain_id subnet_id managed primary provision execution
      tag attached_to
      is_legacy is_management_os connected dynamic_mac_address_enabled
      mac_address_spoofing dhcp_guard router_guard allow_teaming
      compute_attributes
      vlan_operation_mode vlan_private_mode access_vlan_id native_vlan_id
      primary_vlan_id secondary_vlan_id secondary_vlan_ids allowed_vlan_ids
    ].freeze

    # The writable attributes of Fog::Hyperv::Compute::HardDrive, the plugin's
    # basename/size accessors, the form's structural key, and datastore — the
    # shared volume the disk is placed on, membership-checked before a read.
    HDD_KEYS = %i[
      _delete id identity name basename size size_bytes path datastore
      controller_number controller_type maximum_iops minimum_iops
    ].freeze

    DVD_KEYS = %i[id identity name path controller_number controller_position].freeze

    CONTEXT_KEYS = { nic: NIC_KEYS, hdd: HDD_KEYS, dvd: DVD_KEYS }.freeze

    # A machine hash nests a NIC's items under interfaces_attributes and a
    # disk's under volumes_attributes; a NIC item round-trips its VLAN block
    # under compute_attributes, which is the same model's keys again.
    VM_CHILD_CONTEXTS = { interfaces_attributes: :nic, volumes_attributes: :hdd }.freeze
    INDEXED_KEY = /\A\d+\z/

    class << self
      def guid?(value)
        !!(value.to_s =~ GUID_PATTERN)
      end

      # The URL VM id, the nested device ids, every lookup key: a machine is
      # addressed by the GUID Hyper-V gave it and by nothing else. Names went
      # into fog's name path until this line refused them; the owner lookup
      # takes the same id.
      def validate_id!(value)
        return if value.present? && guid?(value)

        raise ForemanHyperv::UnsafeIdentifier,
              _('A virtual machine must be addressed by the GUID Hyper-V gave it; nothing was asked ' \
                'of the host with this identifier')
      end

      # The deep walk, on a symbolised copy: nothing here rewrites or
      # forwards, it only decides. Attributes arrive as one hash or as the
      # call's keywords — both forms are taken, never a mix.
      def validate_hash!(attrs = nil, context: :vm, **keyword_attrs)
        raise unsafe(:attributes) if attrs && keyword_attrs.any?

        attrs = keyword_attrs if attrs.nil?
        attrs = attrs.to_hash if attrs.respond_to?(:to_hash)
        raise unsafe(:attributes) unless attrs.is_a?(Hash)

        walk(deep_symbolize(attrs), context: context)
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

        # Device identities round-tripped from the endpoint's or the DB's own
        # answers: GUID-shaped, numeric row id, or Microsoft: WMI path — and
        # nothing else. The refusal class is the same as for a bad machine id:
        # the value could not have come from the shapes Hyper-V reports.
        if DEVICE_ID_KEYS.include?(key) && value.present?
          text = value.to_s
          return if text.match?(GUID_PATTERN) || text.match?(WMI_DEVICE_PATH) || text.match?(DB_ROW_ID)

          raise ForemanHyperv::UnsafeIdentifier,
                _('A device identifier must be the GUID, the Microsoft: device path, or the form row ' \
                  'id the endpoint reported; nothing was asked of the machine with this identifier')
        end

        if context == :vm
          # Fog's own constructor is the key guard one layer down: a key with
          # no setter there fails as UnknownAttribute, so only keys fog would
          # happily accept but this resource must own are refused here.
          raise unsafe(key) if FORBIDDEN_VM_KEYS.include?(key) && value.present?

          return
        end

        # A nested hash no model of ours describes: the key decides nothing on
        # the wire until a fog constructor sees it, and that constructor is
        # the guard (the same reasoning as the machine context above).
        return if context == :generic

        # NIC/disk/DVD hashes are dispatched through send(), so the key list
        # is the fixpoint: not-on-the-list is refused whatever it would reach.
        raise unsafe(key) unless CONTEXT_KEYS.fetch(context).include?(key)
      end

      # Only structure is checked: a scalar's text is fog's to quote at the
      # wire, and no field of this resource curates characters any more.
      def check_value!(key, value, context:)
        case value
        when Hash
          check_hash!(key, value, context: context)
        when Array
          value.each { |item| check_value!(key, item, context: context) }
        end
      end

      # Nested hashes arrive two ways: as the indexed form the web form
      # submits ({"0" => {...}, "1" => {...}}) and as the plain item the API
      # and hammer submit. The indexed wrapper is unwrapped so items meet
      # their model's key list, not the index.
      def check_hash!(key, value, context:)
        child = child_context(key, context)
        if CONTEXT_KEYS.key?(child) && indexed_collection?(value)
          value.each_value do |item|
            check_hash!(key, item, context: context) if item.is_a?(Hash)
          end
          return
        end

        walk(deep_symbolize(value), context: child)
      end

      def indexed_collection?(hash)
        hash.any? && hash.keys.all? { |k| k.to_s.match?(INDEXED_KEY) }
      end

      def child_context(key, context)
        return VM_CHILD_CONTEXTS.fetch(key, :generic) if context == :vm
        return :nic if context == :nic && key == :compute_attributes

        :generic
      end

      def deep_symbolize(value)
        value.to_hash.deep_symbolize_keys
      rescue NoMethodError
        value
      end

      def unsafe(key)
        # Hash keys arrive from user params too, so the field name is only
        # quoted back when it is a bare word: anything else could smuggle a
        # log line, or a stray percent sign into Foreman::Exception's later
        # sprintf of this very message.
        field = key.to_s
        field = 'an unrecognised field' unless field.match?(/\A[A-Za-z0-9_]+\z/)
        message = _('Refusing to send this to the Hyper-V host: the value for ' \
                    '\'%<field>s\' is not text that field is allowed to carry')

        ForemanHyperv::UnsafeIdentifier.new(format(message, field: field))
      end
    end
  end
end
