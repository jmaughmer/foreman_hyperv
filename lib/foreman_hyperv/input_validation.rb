# frozen_string_literal: true

# Only the constants file: the GUID pattern this gate anchors to is the
# same constant fog's Servers#get tests, and constants.rb carries nothing else.
require 'fog/hyperv/constants'

module ForemanHyperv
  # The structural gate in front of fog-hyperv, run at the entry of every
  # method that takes user text: new_vm, create_vm, save_vm, new_interface,
  # new_volume, new_cdrom, find_vm_by_uuid and vm_from_cluster_owner.
  #
  # Quoting lives at the wire boundary: fog-hyperv interpolates user text
  # into its PowerShell scripts only through its quoted-literal utility, so
  # this gate stopped curating characters. A character allowlist there was a
  # second, stricter compiler for a language the boundary already escapes —
  # and it kept refusing honest values (an IPv4 in a NIC row, a WMI device
  # path on edit, a UNC boot-disk shelf) while the injection it feared was
  # already gone. What still refuses is SHAPE whose violation changes meaning:
  #
  #   * A machine or switch is addressed by GUID and nothing else: fog takes
  #     its by-id branch on exactly that shape, so "the plugin accepts this
  #     id" and "fog looks it up by id" cannot drift, and a GUID carrying a
  #     trailing payload never reaches a lookup.
  #   * A device identity round-tripped from the endpoint's or the DB's own
  #     answers keeps one of the shapes those answers take; script text in an
  #     id field is forged, not round-tripped.
  #   * Keys that would override how this resource uses fog carry no value on
  #     a machine hash.
  #   * NIC, disk and DVD hashes are dispatched with send(), which reaches
  #     every setter that exists, so their keys stay on a fixed list.
  #
  # Refusal, never sanitisation: a rejected value is never rewritten and
  # never forwarded, and the message names the field but never echoes the
  # value — the string is attacker-chosen and belongs nowhere near a log line
  # or a flash message. The three placement strings — computer_name,
  # cluster_name, datastore — are additionally membership-checked against what
  # the hypervisor itself reported; that is the compute resource's job (it
  # owns the reads) and lives in Hyperv#validate_placement!. The membership
  # reads are unfiltered and the comparison happens in Ruby, so a user string
  # never enters one.
  module InputValidation
    # Anchored on fog's own constant, with \A..\z and not ^..$: a value
    # accepted here is exactly a value Fog::Hyperv::Compute::Servers#get takes
    # down its id: branch, and a trailing newline plus a payload does not slip
    # the anchor the way a $ anchor would.
    GUID_PATTERN = /\A#{Fog::Hyperv::GUID}\z/i

    # Keys whose value addresses a MACHINE or a SWITCH on the wire and is
    # accepted only GUID-shaped, wherever it appears.
    GUID_KEYS = %i[vm_id switch_id].freeze

    # Keys whose value identifies a DEVICE INSIDE an already-GUID-addressed
    # machine, which the edit form round-trips from what the endpoint and the
    # DB report. These values select nothing on the wire — an unmatched one
    # matches no device — but they still ride to interpolation sinks, so the
    # endpoint's own shapes are what is accepted: a GUID, a numeric row id, or
    # a Microsoft:-prefixed WMI path whose segments are GUIDs, controller
    # numbers, or drive letters. Names, script text, and path traversal stay
    # refused.
    DEVICE_ID_KEYS = %i[id identity].freeze
    WMI_DEVICE_PATH = /\AMicrosoft:#{Fog::Hyperv::GUID}(?:\\(?:#{Fog::Hyperv::GUID}|\d+|[A-Z]))*\z/i
    DB_ROW_ID = /\A\d+\z/

    # Keys a machine hash must never carry a value under. path is fog's own
    # create target and only this resource sets it (from a cluster shared
    # volume); service would replace the fog connection itself. computer_name
    # is not here at the machine level because the placement form legitimately
    # submits one — it is membership-checked instead — and inside the device
    # hashes it is absent from their key lists entirely: the node a device
    # lives on is this resource's placement decision, never a device field.
    FORBIDDEN_VM_KEYS = %i[path service].freeze

    # The key lists the send() dispatch needs as its fixpoint. They are the
    # fog model's writable attribute set, the plugin's accessors over it, and
    # the form traffic that names nothing Hyper-V is asked to do: core's
    # host_interfaces_attrs merges ip/ip6 onto every physical NIC, and the
    # host form's EDIT submits each NIC's full row (identifier/domain_id/
    # subnet_id/managed/primary/provision/execution/tag/attached_to) because
    # the attributes merge copies interfaces_attributes wholesale into the
    # compute hash. update_interfaces picks its own keys, so those columns
    # reach no fog setter — but send() would still find a setter for any key
    # that has one, which is why the list, not respond_to?, is the guard.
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

    # The writable attribute set of Fog::Hyperv::Compute::HardDrive, the
    # plugin's basename/size accessors over it, the form's structural key, and
    # datastore — the shared volume this resource is asked to place the disk
    # on, membership-checked before anything reads it.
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
      # into fog's name path — the builder sink — until this line refused
      # them; the lookup that answers "which node owns it" takes the same id.
      def validate_id!(value)
        return if value.present? && guid?(value)

        raise ForemanHyperv::UnsafeIdentifier,
              _('A virtual machine must be addressed by the GUID Hyper-V gave it; nothing was asked ' \
                'of the host with this identifier')
      end

      # The deep walk. The hash is normalised into symbols on a copy: nothing
      # here rewrites or forwards anything, it only decides. Attributes arrive
      # either as one hash or as the keywords of the call itself — Ruby 3 does
      # not fold lone keywords into a positional hash, so both forms are taken,
      # never a mix.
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
