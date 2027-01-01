# frozen_string_literal: true

require 'test_helper'
require 'active_support/test_case'

ENV['RAILS_ENV'] = 'test'
unless defined?(FOREMAN_BOOT)
  FOREMAN_BOOT = [
    File.expand_path('../../config/environment.rb', __dir__),
    File.expand_path('../../../config/environment.rb', __dir__),
    File.expand_path('../../../../config/environment.rb', __dir__)
  ].find { |path| File.exist?(path) }
end
require FOREMAN_BOOT if FOREMAN_BOOT && !(defined?(Rails) && Rails.application)

require 'fog/hyperv' if FOREMAN_BOOT || (defined?(Rails) && Rails.application)

# bootdisk PR-5: the OPT-IN. Until this PR no host could even SAVE with
# provision_method 'bootdisk': Host::Managed#provision_method_in_capabilities
# (managed.rb:330, body :945-952) validates the chosen method against
# host.capabilities, and our compute resource answered only [:build]. This
# suite owns:
#
# (1) the :bootdisk word itself — appended AFTER :build, because core's
#     provision_method DEFAULT is capabilities.first (managed.rb:749), and
#     answered from static facts only, because the capability validation runs
#     on EVERY managed save — including /unattended/built — so a setting- or
#     endpoint-derived word strands in-flight hosts the moment an operator
#     flips it (plan review, blocking A). The precedent is foreman_bootdisk's
#     own compute-resource extension, verbatim: `def capabilities; super + [:bootdisk]; end`.
#     The old-fog case needs NO gate here: the quartet's own PR-2 gates refuse
#     the ride with BOOTDISK_CAPABILITY_REFUSAL at build time — loud, and
#     never a validation that flaps.
# (2) the iso_upload_storage plumbing: foreman_bootdisk reads exactly
#     compute_attributes.dig(:iso_upload_storage) at orchestration time
#     (orchestration/compute.rb:76-78) and NOTHING in the gem writes it — the
#     input path is the API/hammer/console. So the key must PASS input
#     validation (the values are Windows volume paths; characters are fog's
#     at the wire and MEMBERSHIP is what decides which shelf the host
#     accepts, so any text passes the structural gate) and survive core's new_vm
#     mass-assign (FogExtensions::Hyperv::Server gains an attr_accessor — the
#     the contract/36 pattern; the create path is safe already because create_vm
#     builds servers.new from an explicit kwarg list).
# (3) Decision 5's create-time Secure-Boot refusal, DELETED by PR 4: the
#     first pass refused a bootdisk create or ride whose firmware resolved
#     Secure Boot ON, because the generated ISO was never booted under the
#     default Gen2 MicrosoftWindows template. The bootdisk flow now RIDES
#     Secure Boot — the attach step carries the MicrosoftUEFICertificateAuthority
#     template when the machine reports it, and fog's boot-order write is
#     generation-aware so a BIOS machine rides too. The create seam and the
#     live-ride gate are pinned GONE by the ride tests in this file and
#     hyperv_bootdisk_iso_test.rb.
class HypervBootdiskOptinTest < ActiveSupport::TestCase
  UUID = '1c51c4ee-df90-4cee-a9f7-218888711248'
  CR_URL = 'https://hyperv.example.com:5985'

  def build_cr
    ForemanHyperv::Hyperv.new(name: 'test-cr', url: CR_URL, user: 'u', password: 'p')
  end

  # ---- the :bootdisk word ------------------------------------------------------

  test 'capabilities answers [:build, :bootdisk]: the opt-in word APPENDED after the default' do
    cr = build_cr

    assert_equal %i[build bootdisk], cr.capabilities,
                 'core defaults provision_method to capabilities.first (managed.rb:749) — putting ' \
                 ':bootdisk first would silently move every host that never set a provision_method ' \
                 'onto the bootdisk flow'
  end

  test 'capabilities answers without touching the endpoint: validation runs on every save' do
    cr = build_cr
    # The validation provision_method_in_capabilities runs on EVERY managed
    # save including /unattended/built; a capabilities that dialed the WinRM
    # endpoint would put the endpoint on that path, and a setting-derived word
    # would refuse in-flight hosts the moment an operator removed it (review
    # blocking A). Any client touch must therefore be a loud failure here.
    cr.stubs(:client).raises(RuntimeError, 'capabilities reached the endpoint')

    assert_equal %i[build bootdisk], cr.capabilities
  end

  # ---- iso_upload_storage: validation + fog mass-assign ------------------------

  test 'iso_upload_storage carries an honest Windows volume path or UNC share' do
    ForemanHyperv::InputValidation.validate_hash!(
      { iso_upload_storage: 'C:\\ClusterStorage\\Volume1' }, context: :vm
    )
    ForemanHyperv::InputValidation.validate_hash!(
      { iso_upload_storage: '\\\\cluster.share\\volume' }, context: :vm
    )
  end

  test 'iso_upload_storage is settled by membership at the shelf, not by characters here' do
    # Quoting moved to the fog wire boundary, so the validator no longer
    # curates characters; a shelf string the host never reported is refused
    # by the boot-disk storage-root membership check, before any byte moves.
    ['C:\\VMs"evil', 'C:\\VMs`x', 'C:\\VMs$x', 'C:\\VMs;x', 'C:\\VMs|x'].each do |value|
      ForemanHyperv::InputValidation.validate_hash!({ iso_upload_storage: value }, context: :vm)
    end
  end

  test 'the fog server model carries iso_upload_storage so core new_vm mass-assign survives it' do
    # Host.compute_attributes JSON is where foreman_bootdisk reads the key;
    # the key travels inside the hash core mass-assigns onto the fog model in
    # new_vm (core Host#vm / build-attribute rendering), and fog's
    # merge_attributes raises UnknownAttributeError for a key the model does
    # not know. The the contract/36 pattern: an accessor that exists so the form
    # value rides the model without fog ever persisting it.
    server = Fog::Hyperv::Compute::Server.new(iso_upload_storage: 'C:\\ClusterStorage\\Volume1')

    assert_equal 'C:\\ClusterStorage\\Volume1', server.iso_upload_storage
  end

  # ---- the locked UEFI ride: firmware decides, nothing refuses ---------------------

  # A create that gets past the refusal reaches the endpoint, and this stub
  # makes the FIRST fog touch loud: create_vm's first read is hypervisor (the
  # endpoint self-name — reached from create_vm via the computer/hypervisor
  # line before the compound; without the stub it surfaces as a SocketError
  # backtrace through create_vm). build_client is a LOCAL in create_vm
  # (hyperv.rb), not a method — stubbing it stubs nothing, so the negative
  # tests assert THIS tripwire's message.
  def create_cr
    cr = build_cr
    # The placement check asks this before the first read of the host.
    cr.stubs(:cluster_endpoint?).returns(false)
    cr.stubs(:hypervisor).raises(RuntimeError, 'fog reads started: hypervisor was reached')
    cr
  end

  def bootdisk_create_attrs(foreman_firmware: 'uefi_secure_boot', provision_method: 'bootdisk',
                            firmware_type: 'EFI')
    {
      name: 'bd5.example.com',
      generation: 2,
      memory_startup: 1024,
      processor_count: 1,
      foreman_firmware: foreman_firmware,
      firmware_type: firmware_type,
      provision_method: provision_method,
      iso_upload_storage: 'C:\\ClusterStorage\\Volume1'
    }
  end

  test 'a bootdisk create that names UEFI or Secure Boot firmware rides as Gen 2 without refusal' do
    cr = create_cr
    uefi_attrs = bootdisk_create_attrs(foreman_firmware: 'uefi', firmware_type: 'EFI')
    error = assert_raises(RuntimeError) { cr.create_vm(uefi_attrs) }
    assert_includes error.message, 'fog reads started'

    sb_attrs = bootdisk_create_attrs(foreman_firmware: 'uefi_secure_boot', firmware_type: 'EFI')
    error = assert_raises(RuntimeError) { cr.create_vm(sb_attrs) }
    assert_includes error.message, 'fog reads started'
  end

  test 'bootdisk automatic or blank firmware defaults to Gen 1 even when generation 2 was passed' do
    # The generation the CALLER passed is not the contract — create_vm merges
    # into its own hash and never writes back — so the proof rides the hash
    # fog is actually handed at the compound touch (new_vm_compound).
    ['automatic', ''].each do |firmware|
      cr = create_cr
      cr.unstub(:hypervisor)
      cr.stubs(:hypervisor).returns(Struct.new(:name, :virtual_machine_path).new('NODE1', 'C:\\VMs'))
      fog = BuildTripwire.new
      cr.stubs(:client).returns(fog)
      attrs = bootdisk_create_attrs(foreman_firmware: firmware, firmware_type: :uefi_secure_boot)
      attrs[:generation] = 2

      error = assert_raises(RuntimeError) { cr.create_vm(attrs) }
      assert_includes error.message, 'fog build reached'
      assert_equal 1, fog.attrs[:generation], "#{firmware.inspect} firmware hands fog a Gen 1 machine"
    end
  end
end

# The second fog touch: servers.new receives the built machine attrs, and
# recording them before the raise pins what fog will build.
class BuildTripwire
  attr_reader :attrs

  # The compound create is the fog build touch: the payload's generation IS
  # the machine fog is handed.
  def new_vm_compound(**payload)
    @attrs = payload
    raise 'fog build reached'
  end
end
