# frozen_string_literal: true

module FogExtensions
  module Hyperv
    module Server
      extend ActiveSupport::Concern
      include ActionView::Helpers::NumberHelper

      def to_s
        name
      end

      def folder_name
        name.gsub(/[^0-9A-Za-z.-]/, '_')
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

      def interfaces_attributes=(_attributes); end

      def volumes_attributes=(_attributes); end

      # Fog declares placement_path and owns the disk-folder join; the compute
      # resource names the placement in servers.new.

      def cluster
        @cluster
      end

      def cluster_name
        cluster&.name
      end

      # Membership in the cached cluster listing, answered in Ruby: no user text reaches the wire.
      def cluster_name=(name)
        if name.blank?
          @cluster = nil
          return
        end

        wanted = name.to_s
        found = service.clusters.all.detect do |candidate|
          candidate.name.to_s.casecmp?(wanted) || candidate.id.to_s.casecmp?(wanted)
        end
        unless found
          raise ForemanHyperv::OperationRefused,
                _('Refusing to bind a machine to a cluster this compute resource has not read from ' \
                  'its endpoint; nothing was asked of the host with that name')
        end

        @cluster = found
      end

      def boot_device
        :NetworkAdapter
      end

      def foreman_firmware_type
        return 'bios' if generation_num == 1

        secure_boot_enabled ? 'uefi_secure_boot' : 'uefi'
      end

      def foreman_firmware
        generation_num == 1 ? 'bios' : 'efi'
      end

      def vlan
        nic = network_adapters.first
        return if nic.nil?

        nic.access_vlan_id || nic.native_vlan_id || nic.primary_vlan_id
      end

      def vlan=(vlan)
        logger.warn "using vlan=#{vlan.inspect} on Hyper-V VM, this can lead to unexpected results"
        nic = network_adapters.first
        if vlan.present? && vlan.to_i.positive?
          nic.vlan_operation_mode = :Access if nic.vlan_operation_mode == :Untagged
          case nic.vlan_operation_mode
          when :Access
            nic.access_vlan_id = vlan
          when :Trunk
            nic.native_vlan_id = vlan
          when :Private
            nic.primary_vlan_id = vlan
          end
        else
          nic.vlan_operation_mode = :Untagged
        end
      end

      # Cast with Foreman::Cast.to_bool: '0' is truthy Ruby and must answer off, as the seam reads it.
      def secure_boot_enabled=(enabled)
        return if generation != :UEFI
        return unless persisted?

        firmware.secure_boot = Foreman::Cast.to_bool(enabled) ? :On : :Off
        firmware.save
      end

      def secure_boot_enabled
        return false if generation != :UEFI
        return unless persisted?

        firmware.secure_boot == :On
      end

      def vm_description
        format _('%<cpus>s CPUs and %<ram>s memory'),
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

      def select_nic(fog_nics, nic)
        nic_attrs = nic.compute_attributes

        # Match for exact data
        match   = fog_nics.detect { |fn| fn.id == nic_attrs['id'].presence }
        match ||= fog_nics.detect { |fn| fn.mac == nic.mac }
        # match ||= fog_nics.detect { |fn| fn.name == nic_attrs['name'].presence }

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
        # Limit potentials down to identical configuration, then pick the first.
        endpoint_name = switch_name_resolver&.call(nic_attrs['switch_id'].presence)
        potential = fog_nics.select do |fn|
          fn.switch_id == nic_attrs['switch_id'].presence ||
            fn.switch_name == nic_attrs['switch_name'].presence ||
            (endpoint_name.present? && fn.switch_name == endpoint_name)
        end
        potential.select! do |fn|
          fn.vlan_operation_mode.to_s == (nic_attrs['vlan_operation_mode'].presence || 'Untagged')
        end
        case nic_attrs['vlan_operation_mode']
        when 'Access'
          potential.select! { |fn| fn.access_vlan_id.to_s == nic_attrs['access_vlan_id'] }
        when 'Trunk'
          potential.select! { |fn| fn.native_vlan_id.to_s == nic_attrs['native_vlan_id'] }
          if nic_attrs['allowed_vlan_ids'].present?
            potential.select! do |fn|
              fn.allowed_vlan_ids.split(',').map(&:strip) == nic_attrs['allowed_vlan_ids'].split(',').map(&:strip)
            end
          end
        when 'Private'
          potential.select! { |fn| fn.vlan_private_mode.to_s == nic_attrs['vlan_private_mode'] }
          potential.select! { |fn| fn.primary_vlan_id.to_s == nic_attrs['primary_vlan_id'].to_s } \
            if nic_attrs['primary_vlan_id'].present?

          if nic_attrs['vlan_private_mode'] == 'Promiscuous'
            if nic_attrs['secondary_vlan_ids'].present?
              potential.select! do |fn|
                fn.secondary_vlan_ids.split(',').map(&:strip) ==
                  nic_attrs['secondary_vlan_ids'].split(',').map(&:strip)
              end
            end
          elsif nic_attrs['secondary_vlan_id'].present?
            potential.select! { |fn| fn.secondary_vlan_id.to_s == nic_attrs['secondary_vlan_id'].to_s }
          end
        end
        potential.first
      end
    end
  end
end
