# frozen_string_literal: true

module ForemanHyperv
  module HostManagedExtensions
    extend ActiveSupport::Concern

    def update(attributes = {})
      hyperv_add_attributes(attributes) if provider == 'Hyper-V' && attributes.key?('compute_attributes')

      super
    end

    def setComputeUpdate
      ret = super
      return ret unless provider == 'Hyper-V'

      begin
        hyperv_sync_interfaces
      rescue StandardError => e
        failure format(_('Failed to update a compute %<compute_resource>s instance %<name>s: %<e>s'),
                       compute_resource: compute_resource, name: name, e: e), e
      end
      true
    end

    # W3 option A: the bootdisk_mode attribute says which media the ride
    # mounts. 'light' builds the SAME host config foreman_bootdisk puts in a
    # full-host ISO, but rendered through the gems base bootdisk scope — the
    # scope answers kernel and initrd as HTTP URLs, so the ISO carries only
    # boot bits and the machine fetches the OS kernel from the site smart
    # proxy. The 245 MB crossing stays off the wire per build.
    def bootdisk_generate_iso_image
      return super unless provider == 'Hyper-V' && bootdisk_media_mode == 'light'
      # The gems own full-host gate (orchestration/compute.rb:47): without
      # both templates there is no host config to render light.
      return super unless build? && provisioning_template(kind: :PXELinux) && provisioning_template(kind: :PXEGrub2)

      logger.info "Generating LIGHT boot disk config image for #{name}: the machine fetches its kernel"
      ForemanBootdisk::ISOGenerator.generate(
        isolinux: ForemanBootdisk::ISOGenerator.render_template(self, :PXELinux, ForemanBootdisk::Scope::Bootdisk),
        grub: ForemanBootdisk::ISOGenerator.render_template(self, :PXEGrub2, ForemanBootdisk::Scope::Bootdisk),
        dir: Dir.tmpdir
      ) do |image|
        FileUtils.mv image, bootdisk_isofile
      end
    end

    # Explicit wins; the default follows the firmware, because the ISOs BIOS
    # side (isolinux) has no network stack and needs the complete image.
    def bootdisk_media_mode
      mode = compute_attributes&.with_indifferent_access&.dig(:bootdisk_mode).to_s
      return mode if %w[light full].include?(mode)

      attrs = compute_attributes&.with_indifferent_access || {}
      bios = attrs[:generation].to_s == '1' || attrs[:foreman_firmware].to_s == 'bios'
      bios ? 'full' : 'light'
    end

    private

    # Reconcile the mapping between Hyper-V and Foreman interfaces
    def hyperv_sync_interfaces
      unmapped_ifaces = interfaces.select { |iface| iface.physical? && iface.compute_attributes['identity'].blank? }
      return true if unmapped_ifaces.empty?

      logger.info "Mapping #{unmapped_ifaces.count} unknown interfaces for #{name}"

      self.vm = compute_object
      fog_nics = vm.interfaces.dup
      interfaces.each { |iface| fog_nics.delete_if { |vmiface| vmiface.id == iface.compute_attributes['identity'] } }

      unmapped_ifaces.each do |nic|
        logger.debug "Matching #{nic.inspect} against #{fog_nics}"
        selected_nic = vm.select_nic(fog_nics, nic)
        if selected_nic.nil?
          logger.warn "Orchestration::Compute: Could not match network interface #{nic.inspect}"
          raise ArgumentError, format(_('Could not find virtual machine network interface matching %s'),
                                      [nic.identifier, nic.ip, nic.name, nic.type].find(&:present?))
        end

        logger.debug "Orchestration::Compute: nic #{nic.inspect} assigned to #{selected_nic.inspect}"
        nic.mac ||= selected_nic.mac
        nic.save
        fog_nics.delete selected_nic
      end
    end

    # Inject interface attributes into the compute values, to allow modifying Hyper-V configuration on hosts
    def hyperv_add_attributes(attributes)
      # Direct Host#update callers (scripts, console) may carry no interface
      # rows at all; there is nothing to inject then, and NoMethodError on nil
      # is not an answer to a partial update.
      return unless attributes['interfaces_attributes'].respond_to?(:each)

      compute = attributes['compute_attributes'] ||= {}
      compute['interfaces_attributes'] ||= {}

      attributes['interfaces_attributes'].each do |idx, interface|
        compute['interfaces_attributes'][idx] = interface
      end
    end
  end
end
