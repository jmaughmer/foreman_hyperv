# frozen_string_literal: true

module ForemanHyperv
  # Bootdisk payload-staleness guard plus the rebuild power step core's
  # create-only queue leaves unqueued. Core fills blank addresses before the ISO
  # generates, so only a CREATE whose primary NIC uses MAC-based IPAM (EUI-64,
  # filled after Hyper-V assigns the MAC) can go stale; a rebuild runs
  # queue_compute_update, which has no IPAM step.
  module BootdiskSeam
    extend ActiveSupport::Concern

    included do
      validate :validate_bootdisk_payload_would_go_stale
      after_validation :queue_bootdisk_rebuild_power_up
    end

    def bootdisk_payload_would_go_stale?
      # The seam is included onto Host::Managed, so it rides every provider;
      # the payload-staleness contract is Hyper-V's alone.
      return false unless provider == 'Hyper-V'
      return false unless provision_method == 'bootdisk'
      return false unless (old.nil? || !old&.build?) && build?
      return false unless new_record? || uuid.blank?
      return false unless compute_provides?(:mac)

      # The gate rides the primary nic; detection here keeps a missing primary check_interfaces' error, not a 500.
      primary = interfaces.detect(&:primary)
      return false unless primary
      return false unless primary.mac_based_ipam?(:subnet) || primary.mac_based_ipam?(:subnet6)

      interfaces.select(&:managed).any? do |nic|
        (nic.subnet.present? && nic.ip.blank? && bootdisk_subnet_fills_address?(nic.subnet)) ||
          (nic.subnet6.present? && nic.ip6.blank? && bootdisk_subnet_fills_address?(nic.subnet6))
      end
    end

    def bootdisk_subnet_fills_address?(subnet)
      subnet.ipam.present? && subnet.ipam != IPAM::MODES[:none]
    end

    def validate_bootdisk_payload_would_go_stale
      return unless bootdisk_payload_would_go_stale?

      errors.add(:base, _('The boot disk cannot be built for this host: a managed interface has no ' \
                          'address and the host uses MAC-based IPAM (EUI-64 answers the IPv6 address ' \
                          'only after Hyper-V assigns the MAC on first power-on). The boot disk image ' \
                          'is generated BEFORE that fill, so its payload would carry no address for ' \
                          'that interface. Set the address, or choose a subnet whose IPAM mode answers ' \
                          'addresses before the machine is created.'))
    end

    # A rebuild queues no power-up, so the machine would sit attached and switched off.
    def queue_bootdisk_rebuild_power_up
      # Same ride-every-provider seam: only Hyper-V's rebuild leaves the machine off.
      return unless provider == 'Hyper-V'
      return unless compute? && errors.empty?
      return unless provision_method == 'bootdisk'
      return unless old.present? && !old.build? && build?
      return if new_record? || uuid.blank?

      queue.create(name: _('Power on compute instance %s after the boot disk attach') % self,
                   priority: 901, action: [self, :setBootdiskPowerUp])
      true
    end

    def setBootdiskPowerUp # rubocop:disable Naming/MethodName
      logger.info "Powering on the boot disk machine #{uuid} for #{name} after the ISO attach"
      compute_resource.start_vm(uuid)
    rescue StandardError => e
      failure format(_('Failed to power on a compute %<compute_resource>s instance %<name>s: %<e>s'),
                     compute_resource: compute_resource, name: name, e: e), e
    end

    # Core's rollback rewrites the queued action's set… to del… and calls it
    # (orchestration.rb's execute: "rollback are expected to replace set with
    # del in the method name") — without this counterpart the rollback logs
    # "invalid method delBootdiskPowerUp" and the machine this task powered on
    # keeps booting a build Foreman has rolled back.
    def delBootdiskPowerUp # rubocop:disable Naming/MethodName
      logger.info "Rolling back the boot disk power-up for #{uuid} on #{name}"
      if compute_resource.live_bootdisk_ticket(uuid).present?
        # The ride is still running: its pull task would attach and power a
        # machine whose host record no longer exists. The staged bytes, the
        # claim, the deferred power mark and the task id leave together; the
        # pull task then finds no claim and refuses.
        logger.info "Abandoning the boot disk ride for #{uuid}: the host record rolled back"
        compute_resource.abandon_bootdisk_ride!(uuid)
        return
      end

      vm = compute_resource.find_vm_for_change(uuid)
      return if vm.state == :Off

      compute_resource.stop_vm(uuid)
    rescue StandardError => e
      failure format(_('Failed to roll back the boot disk power-on for %<compute_resource>s instance %<name>s: %<e>s'),
                     compute_resource: compute_resource, name: name, e: e), e
    end
  end
end
