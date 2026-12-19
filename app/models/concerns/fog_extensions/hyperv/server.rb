# frozen_string_literal: true

module FogExtensions
  module Hyperv
    module Server
      extend ActiveSupport::Concern
      include ActionView::Helpers::NumberHelper

      def to_s
        name
      end

      def mac
        network_adapters.first&.mac
      end

      def interfaces
        network_adapters
      end

      def volumes
        hard_drives
      end

      # Not dead: core's fields_for keys its nested-collection path off these
      # writers (a respond_to? on *_attributes=). Without them the new-machine
      # form renders one phantom row and trips a local it never passes; the
      # create path reads the nested attrs from the hash, so the sink is empty.
      def interfaces_attributes=(_attributes); end

      def volumes_attributes=(_attributes); end

      def cluster_name
        @cluster_name
      end

      # The writer stores the name and nothing else — no listing read on every
      # mass-assign. Membership is the compute resource's own gate:
      # validate_placement! refuses a cluster the cached listing does not name,
      # on every new_vm/create_vm/save_vm entry.
      def cluster_name=(name)
        @cluster_name = name.presence&.to_s
      end

      def foreman_firmware_type
        return 'bios' if generation_num == 1

        secure_boot_enabled ? 'uefi_secure_boot' : 'uefi'
      end

      def foreman_firmware
        generation_num == 1 ? 'bios' : 'efi'
      end

      # Cast with Foreman::Cast.to_bool: '0' is truthy Ruby and must answer off, as the seam reads it.
      def secure_boot_enabled=(enabled)
        return if generation != :UEFI
        return unless persisted?

        firmware.secure_boot = Foreman::Cast.to_bool(enabled) ? :On : :Off
        firmware.save
      end

      # SCVMM: the fabric's read surface carries no secure-boot column, so there
      # is no honest on/off to answer — nil is "not read on this channel", and the
      # firmware class rides generation, which the fabric does report.
      def secure_boot_enabled
        return nil if service&.scvmm?

        return false if generation != :UEFI
        return unless persisted?

        firmware.secure_boot == :On
      end

      # SCVMM never carries a vTPM (the frozen verb surface refuses the key), so
      # nil is the honest answer; direct mode rides fog's security read.
      def tpm_enabled
        return nil if service&.scvmm?

        super
      end

      # Core reads this through pretty_vm_attrs (compute_attribute.rb names it a
      # FogExtensions expectation for every resource) to label the compute
      # attribute; without it the label silently blanks.
      def vm_description
        format _('%{cpus} CPUs and %{ram} memory'),
               cpus: processor_count,
               ram: number_to_human_size(memory_startup)
      end

      # The endpoint's switch-GUID-to-name translation, supplied by the compute resource.
      attr_accessor :switch_name_resolver

      # Create-form request state; the write rides the cluster-role request, never this model.
      attr_accessor :auto_failback

      # Lets the form key survive servers.new mass assignment; the write rides the cluster-role request.
      attr_accessor :preferred_owners

      # ISO-upload storage id read back by the bootdisk orchestration; fog never persists it.
      attr_accessor :iso_upload_storage

      # Boot-disk media mode for the generator: 'light' or 'full'.
      attr_accessor :bootdisk_mode

      # The adapters whose MAC address the last SCVMM save wrote; the host stores the addresses.
      attr_accessor :scvmm_written_adapters

      # SCVMM create-form placement/image state: read by _base_scvmm and
      # round-tripped through scvmm_preview_vm; fog never persists these.
      attr_accessor :vm_host, :vm_template_id, :hardware_profile_id, :storage_classification_id

      # The create's default boot rung: the new-machine preview answers it for
      # the form's boot-device select (select_f reads the object's value), and
      # the create defaults the same rung when the submitted key is absent.
      def boot_device
        :NetworkAdapter
      end

      # The SCVMM identity round-trip: the keys the SCVMM form and core's
      # change-detect compare an existing machine against. The SCVMM attributes
      # ride as fog declares them (scvmm_id, cloud, host group, cluster, job);
      # a direct-mode machine answers the core keys only.
      def compute_attributes
        attributes
          .slice(
            :name, :computer_name, :generation,
            :memory_startup, :processor_count, :notes,
            :scvmm_id, :cloud_id, :cloud_name, :host_group_id,
            :host_cluster_name, :scvmm_job_id, :scvmm_status
          )
          .compact
      end

      def select_nic(fog_nics, nic)
        nic_attrs = nic.compute_attributes

        # Match for exact data — only on data actually stated: nil == nil
        # would bind a multi-NIC machine's first adapter to a row that
        # states neither id nor MAC.
        match = nil
        match = fog_nics.detect { |fn| fn.id == nic_attrs['id'].presence } if nic_attrs['id'].present?
        match ||= fog_nics.detect { |fn| fn.mac == nic.mac } if nic.mac.present?

        # No stated intent and no MAC: a single-adapter machine matches its one adapter; more, no guess.
        match ||= if nic_attrs.blank? && nic.mac.blank? && fog_nics.size == 1
                    fog_nics.first
                  else
                    network_match(fog_nics, nic_attrs)
                  end
        return unless match

        # Store Hyper-V ID in compute attributes
        nic.compute_attributes['identity'] = match.id

        match
      end

      private

      # The networking rung: narrow to identical switch and VLAN configuration, then take the first.
      def network_match(fog_nics, nic_attrs)
        return scvmm_network_match(fog_nics, nic_attrs) if service&.scvmm?

        # Limit potentials down to identical configuration, then pick the first.
        switch_id = nic_attrs['switch_id'].presence
        switch_names = [nic_attrs['switch_name'].presence, switch_name_resolver&.call(switch_id)].compact
        potential = fog_nics.select do |fn|
          # An interface without a switch takes an adapter without one, and only then.
          next fn.switch_id.blank? && fn.switch_name.blank? if switch_id.nil? && switch_names.empty?

          (switch_id && fn.switch_id == switch_id) || switch_names.include?(fn.switch_name)
        end
        potential.select! do |fn|
          fn.vlan_operation_mode.to_s == (nic_attrs['vlan_operation_mode'].presence || 'Untagged')
        end
        case nic_attrs['vlan_operation_mode']
        when 'Access'
          potential.select! { |fn| fn.access_vlan_id.to_s == nic_attrs['access_vlan_id'].to_s }
        when 'Trunk'
          potential.select! { |fn| fn.native_vlan_id.to_s == nic_attrs['native_vlan_id'].to_s }
          if nic_attrs['allowed_vlan_ids'].present?
            potential.select! do |fn|
              fn.allowed_vlan_ids.to_s.split(',').map(&:strip) ==
                nic_attrs['allowed_vlan_ids'].to_s.split(',').map(&:strip)
            end
          end
        when 'Private'
          potential.select! { |fn| fn.vlan_private_mode.to_s == nic_attrs['vlan_private_mode'].to_s }
          potential.select! { |fn| fn.primary_vlan_id.to_s == nic_attrs['primary_vlan_id'].to_s } \
            if nic_attrs['primary_vlan_id'].present?

          if nic_attrs['vlan_private_mode'] == 'Promiscuous'
            if nic_attrs['secondary_vlan_ids'].present?
              potential.select! do |fn|
                fn.secondary_vlan_ids.to_s.split(',').map(&:strip) ==
                  nic_attrs['secondary_vlan_ids'].to_s.split(',').map(&:strip)
              end
            end
          elsif nic_attrs['secondary_vlan_id'].present?
            potential.select! { |fn| fn.secondary_vlan_id.to_s == nic_attrs['secondary_vlan_id'].to_s }
          end
        end
        potential.first
      end

      # The SCVMM networking rung: the narrowing
      # answers from the facts the channel carries. The display summary's NIC
      # rows natively carry the VM network + the VLAN (vlan_enabled/vlan_id)
      # — the match's facts ride the rows in hand, so the direct rung's
      # separate narrowing reads (fog's vlan_setting family — the host-side
      # Get-VMNetworkAdapterVlan compound, no SCVMM counterpart) never run
      # here and the addressing boundary stays un-crossed — the wire's own
      # refusal names the boundary. The operation-mode vocabulary (Untagged/Access/
      # Trunk/Private + native/allowed/secondary) is a direct-mode shape: the
      # SCVMM adapter surface carries no modes and the SCVMM NIC write surface
      # accepts none (measured: vlans_enabled + vlan_id only). Each rung
      # narrows only what the ask states — a blank VLAN ask is the gate's own
      # "no VLAN intent" vocabulary: it narrows nothing, never demands
      # "untagged" (a subnet-carried VLAN is a fabric fact the ask does not
      # state). Ids compare the fabric's case-insensitive way.
      def scvmm_network_match(fog_nics, nic_attrs)
        potential = fog_nics
        network_id = nic_attrs['vm_network_id'].presence
        vlan_id = nic_attrs['vlan_id'].presence
        potential = potential.select { |fn| fn.vm_network_id.to_s.casecmp(network_id.to_s).zero? } if network_id
        potential = potential.select { |fn| fn.vlan_enabled && fn.vlan_id.to_s == vlan_id.to_s } if vlan_id
        potential.first
      end
    end
  end
end
