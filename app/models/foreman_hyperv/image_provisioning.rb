# frozen_string_literal: true

require 'fileutils'
require 'tmpdir'

module ForemanHyperv
  # SCVMM template images and the NoCloud data disk used to provision them.
  module ImageProvisioning
    ApiImage = Struct.new(:uuid, :name, :username, :user_data)

    def user_data_supported?
      true
    end

    def available_images
      return [] unless scvmm_management?

      Array(scvmm_vm_templates).map do |row|
        ApiImage.new(row[:id], row[:name], nil, true)
      end
    rescue StandardError
      []
    end

    def image_exists?(image)
      available_images.any? do |candidate|
        candidate.uuid.to_s == image.to_s || candidate.name.to_s == image.to_s
      end
    end

    def scvmm_capabilities
      %i[build bootdisk image]
    end

    def stage_cloud_init_iso(instance_id:, hostname:, user_data:)
      directory = Dir.mktmpdir('hyperv-cidata')
      iso_path = File.join(directory, 'cloud-init.iso')
      ForemanHyperv::CloudInitIso.build(instance_id: instance_id, hostname: hostname,
                                        user_data: user_data, output_path: iso_path)
      ForemanHyperv::BootdiskTransfer.stage(iso_path)
    ensure
      FileUtils.remove_entry(directory) if directory && File.directory?(directory)
    end
  end
end
