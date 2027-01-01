# frozen_string_literal: true

require 'test_helper'
require 'tmpdir'

class HypervImageProvisioningTest < ActiveSupport::TestCase
  def build_cr(mode: 'scvmm')
    ForemanHyperv::Hyperv.new(
      name: 'hyperv-test',
      url: 'http://hyperv.example.com:5985/wsman',
      user: 'Administrator',
      password: 'secret',
      attrs: { hyperv_management_mode: mode }
    )
  end

  def test_cloud_init_iso_builds_valid_ecma119_cidata_image
    Dir.mktmpdir('cidata-test') do |dir|
      iso_path = File.join(dir, 'cidata.iso')
      user_data = "#cloud-config\nhostname: web1\n"

      ForemanHyperv::CloudInitIso.build(
        instance_id: 'vm-123',
        hostname: 'web1.example.com',
        user_data: user_data,
        output_path: iso_path
      )

      bytes = File.binread(iso_path)
      pvd = bytes[16 * 2048, 2048]
      assert_equal 'CD001', pvd[1, 5]
      assert_equal 'CIDATA', pvd[40, 32].strip
      assert_equal 2048, pvd[128, 2].unpack1('v')
      assert_equal 2048, pvd[130, 2].unpack1('n')
      assert_includes bytes, "instance-id: vm-123\nlocal-hostname: web1.example.com\n".b
      assert_includes bytes, user_data.b
    end
  end

  def test_available_images_and_image_exists_in_scvmm_and_direct_modes
    scvmm = build_cr(mode: 'scvmm')
    scvmm.stubs(:scvmm_vm_templates).returns([{ id: 'tpl-1', name: 'RHEL9-Gold' }])

    assert scvmm.user_data_supported?
    images = scvmm.available_images
    assert_equal 1, images.size
    assert_equal 'tpl-1', images.first.uuid
    assert_equal 'RHEL9-Gold', images.first.name
    assert scvmm.image_exists?('tpl-1')
    assert scvmm.image_exists?('RHEL9-Gold')
    assert_not scvmm.image_exists?('missing')

    direct = build_cr(mode: 'direct')
    assert_equal [], direct.available_images
  end

  def test_stage_cloud_init_iso_stages_via_bootdisk_transfer
    cr = build_cr(mode: 'scvmm')
    staged = ForemanHyperv::BootdiskTransfer::Staged.new(
      nonce: 'a' * 32, url: 'https://foreman.example.com/bootdisk-pull/a.iso', sha256: '0' * 64, bytes: 45_056
    )
    ForemanHyperv::BootdiskTransfer.expects(:stage).with { |path| File.exist?(path) }.returns(staged)

    result = cr.stage_cloud_init_iso(instance_id: 'vm-1', hostname: 'web1', user_data: "#cloud-config\n")
    assert_equal staged, result
  end
end
