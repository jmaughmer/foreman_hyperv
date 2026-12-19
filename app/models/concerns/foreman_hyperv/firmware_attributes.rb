# frozen_string_literal: true

module ForemanHyperv
  # Hyper-V has no firmware setting of its own: gen1 is BIOS, gen2 is UEFI.
  # The firmware merge resolves the form's choice into the generation and
  # secure-boot settings the machine is built with.
  module FirmwareAttributes
    extend ActiveSupport::Concern

    protected

    # Hyper-V has no firmware setting of its own: gen1 is BIOS, gen2 is UEFI.
    # Turn the resolved firmware into the generation and secure-boot settings.
    def apply_firmware_attributes(attr, set_generation: true)
      firmware_type = attr.delete(:firmware_type).to_s
      arguments = [attr[:foreman_firmware], firmware_type]
      # Foreman takes the provision method from 3.18 on.
      arguments << attr[:provision_method] if method(:process_firmware_attributes).parameters.size > 2
      attr.merge!(process_firmware_attributes(*arguments))

      # A boot disk follows its firmware: an explicit UEFI (or Secure Boot)
      # choice rides Gen 2 with the security settings the firmware merge just
      # composed; Automatic, blank, or BIOS is a Gen 1 machine. The generation
      # override rides the merge so it beats vm_instance_defaults' generation.
      if set_generation && attr[:provision_method].to_s == 'bootdisk'
        attr[:generation] = attr[:foreman_firmware].to_s.include?('efi') ? 2 : 1
        return attr
      end

      # The generation is only set when a firmware was actually chosen, hosts that
      # carry no firmware at all keep the default generation.
      return attr if !set_generation || attr[:foreman_firmware].blank?

      firmware = resolve_automatic_firmware(attr[:firmware], firmware_type)
      attr[:generation] = firmware == 'bios' ? 1 : 2
      attr
    end

    def generate_secure_boot_settings(firmware)
      return {} unless firmware.to_s.include?('efi')

      {
        secure_boot_enabled: firmware.to_s.end_with?('secure_boot')
      }
    end
  end
end
