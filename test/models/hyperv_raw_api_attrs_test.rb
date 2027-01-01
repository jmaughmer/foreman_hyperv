# frozen_string_literal: true

require 'test_helper'

# Vhd rides the plugin's size_bytes= but is loaded nowhere at boot: the
# engine requires the server/network_adapter/hard_drive models, fog resolves
# Vhd through the instantiated client's own model machinery, and this suite
# stubs the client — so it names the file the way the engine names the
# others (mirrors lib/foreman_hyperv/engine.rb).
require 'fog/hyperv/compute/models/vhd'

# the raw API's compute attributes say what they did.
#
# The forms and the raw API do not send the same hashes. The compute form
# (compute_resources_vms/form/hyperv/_base.html.erb) carries a firmware radio
# and NO Secure-Boot checkbox, so a form rider never submits
# secure_boot_enabled on its own — the write's boolean normally arrives
# merged from the firmware name (the BIOS-resolving corner generates no
# settings, leaving a submitted flag for the setter's cast to read). It
# also never submits a per-volume datastore. A raw API creator
# documents BOTH keys
# (core documents datastore on volumes_attributes, and this plugin gives the
# key meaning: validate_placement! checks its membership against the
# cluster's own shared-volume listing and placement_storage composes the
# placement from it) and sends them as STRINGS — the shape every console
# produces. Three defects sat on that path, all hit by the first
# Server-2022 clustered machine driven through the raw API:
#
#   1. the create path hands the submitted flag straight to fog_extensions'
#      secure_boot_enabled=, which read its TRUTHINESS — and '0', the string
#      for "off", is truthy Ruby. The create seam had already cast the same
#      string with Foreman::Cast.to_bool and answered off, so a create that
#      asked for Secure Boot off passed the bootdisk seam, wrote
#      -EnableSecureBoot On, and met the ride gate's refusal minutes later.
#      The cast now
#      sits in the setter, the one choke point every caller passes through;
#      these tests pin '0'/'false'/false to :Off and '1'/'true'/true to :On,
#      and pin the seam and the live write answering ONE string the same way.
#
#   2. save_vm gated the write on foreman_firmware being present, so a bare
#      secure_boot_enabled PUT answered 200 and changed nothing (the update
#      came back 200 while the endpoint kept reading uefi_secure_boot). The
#      key's presence is now the request: a bare
#      secure_boot_enabled write reaches the endpoint, and the
#      foreman_firmware branch — whose merged boolean wins over a stale
#      companion flag — is pinned unchanged.
#
#   3. volumes_attributes datastore died in new_vm's volume assignment with
#      NoMethodError (undefined method `datastore=' for
#      Fog::Hyperv::Compute::HardDrive) before placement was ever asked. The accessor on the
#      plugin's HardDrive extension makes the assignment survive; the value
#      is answered from the request hash, and fog never persists the key —
#      it is not a declared fog attribute, so it stays out of every request
#      the model composes (the iso_upload_storage pattern on Server).
#
#   4. save_vm validated the SUBMITTED hash whole, so a raw-API edit naming
#      one setting raised "VM lacks memory" (the form's untouched fields were
#      simply absent), and an edit omitting a field overwrote the machine's
#      value with the blank of a field never sent. save_vm now validates the
#      machine's own attribute map merged with the submission, and writes
#      only the keys the submission named; the merge source is the model
#      the writers finder already fetched, so a save adds no endpoint read.
class HypervRawApiAttrsTest < ActiveSupport::TestCase
  HOST = 'node1'
  VOL1 = 'C:\ClusterStorage\Volume1'
  VOL2 = 'C:\ClusterStorage\Volume2'
  CR_URL = "http://#{HOST}:5985/wsman".freeze
  UUID = '7e5cfebe-e6f1-4923-bb32-7e471ed58a69'

  # Device identifiers take the shape the endpoint really reports: the
  # validation layer refuses any other id before the wire, so the test rows
  # carry GUIDs the way the form does.
  GHOST_GUID = 'cccc1111-2222-3333-4444-555566667777'
  DRIVE_A_GUID = 'aaaa1111-2222-3333-4444-555566667777'
  DRIVE_B_GUID = 'bbbb1111-2222-3333-4444-555566667777'
  NIC_GUID = 'dddd1111-2222-3333-4444-555566667777'

  # The firmware collection exactly as the Server writer drives it: records
  # the verb it is given and counts the saves, so a test can tell a write
  # that reached the endpoint (Set-VMFirmware) from one that never left.
  class FirmwareRec
    attr_accessor :secure_boot
    attr_reader :saves

    def initialize(state = :On)
      @secure_boot = state
      @saves = 0
    end

    def save
      @saves += 1
    end
  end

  # The security collection exactly as save_vm's TPM branch drives it.
  class SecurityRec
    attr_accessor :tpm_enabled
    attr_reader :key_protector, :saves

    def initialize
      @saves = 0
    end

    def change_key_protector(mode)
      @key_protector = mode
    end

    def save
      @saves += 1
    end
  end

  # A fog NIC as the edit path writes it: the setters fog declares, and
  # nothing else — the Foreman-only keys that ride the same payload answer
  # no setter here exactly as they answer none on fog.
  class NicRec
    attr_accessor :mac, :identity, :switch_name
    attr_reader :saves

    def initialize(identity)
      @identity = identity
      @saves = 0
    end

    # fog's adapter declares `identity :id` — the two names are one value,
    # and the edit path's one-pass index reads id.
    def id
      identity
    end

    def save
      @saves += 1
    end
  end

  # fog's per-machine adapter collection as the edit path finds it: get()
  # answers the row by identity, new() mints — and the test can see it mint.
  class NetworkAdaptersRec
    attr_reader :created

    def initialize(nics)
      @nics = nics
      @created = []
    end

    # fog's adapter collection answers .all; the edit path's one-pass read
    # of every identity the edit carries starts here.
    def all
      @nics
    end

    def get(identity)
      @nics.detect { |nic| nic.identity == identity }
    end

    def new(_attributes = nil)
      nic = NicRec.new(nil)
      @created << nic
      nic
    end
  end

  # A machine built the way fog's servers.new builds one — with the plugin's
  # REAL fog extension prepended, so the tests exercise the shipped writer
  # rather than a stub of it. Gen-2 like every machine the firmware apply
  # resolves today; the host answers Secure Boot ON for a fresh Gen-2
  # machine, which is where the recorder starts; create()
  # persists exactly as fog's does.
  class RawApiVm
    prepend FogExtensions::Hyperv::Server

    attr_reader :new_attributes, :generation, :firmware, :create_kwargs, :security
    attr_accessor :network_adapters, :hard_drives, :id, :notes, :processor_count,
                  :dynamic_memory_enabled, :memory_minimum, :memory_maximum, :memory_startup,
                  :placement_path, :path

    def initialize(attributes = {}, persisted: false, firmware: :On)
      @new_attributes = (attributes || {}).dup
      # fog's declared hypervenum coerces the request's 1/2 to BIOS/UEFI at
      # construction; the double answers the same way.
      @generation = @new_attributes[:generation].to_i == 1 ? :BIOS : :UEFI
      @firmware = FirmwareRec.new(firmware)
      @security = SecurityRec.new
      # The memory accessors answer the machine's current state, the way the
      # fog model's declared attributes do — save_vm reads and writes them.
      @dynamic_memory_enabled = @new_attributes[:dynamic_memory_enabled]
      @memory_minimum = @new_attributes[:memory_minimum]
      @memory_maximum = @new_attributes[:memory_maximum]
      @memory_startup = @new_attributes[:memory_startup]
      @hard_drives = RawApiHardDrives.new([])
      @network_adapters = RawApiNetworkAdapters.new
      @persisted = persisted
    end

    def name
      @new_attributes[:name]
    end

    def computer_name
      @new_attributes[:computer_name]
    end

    # The compound-era machine carries the identity the create asked for.
    def computer_name=(value)
      @new_attributes[:computer_name] = value
    end

    def teardown(**_kwargs); end

    def service
      nil
    end

    # Fog::Model#attributes: the machine's current state as save_vm's merge
    # source. The construction arguments ARE this machine's read in the
    # double's world, normalised the way the declared fog attributes type them.
    def attributes
      {
        id: @new_attributes[:id], name: name, computer_name: computer_name,
        memory_startup: @new_attributes[:memory_startup].to_i,
        memory_minimum: @new_attributes[:memory_minimum].to_i,
        memory_maximum: @new_attributes[:memory_maximum].to_i,
        processor_count: @new_attributes[:processor_count].to_i,
        dynamic_memory_enabled: @new_attributes[:dynamic_memory_enabled],
        notes: @new_attributes[:notes]
      }
    end

    def persisted?
      @persisted
    end

    def dirty?
      false
    end

    def create(**attrs)
      @create_kwargs = attrs
      @persisted = true
    end

    def start; end

    # The edit path reads the machine's power state to decide which legacy
    # writes are legal; the persisted double is stopped, as fog answers it.
    def state
      :Off
    end

    # vm.vhds is the service-backed collection the real model answers; the
    # double records the VHD builds the walk asked for.
    def vhds
      @vhds ||= RawApiVhds.new
    end
  end

  # The drive rows the walk attaches: the double answers the collection
  # surface the walk reads (index_by, first) and records what it attaches.
  class RawApiHardDrives
    include Enumerable

    attr_reader :attached

    def initialize(drives = [])
      @drives = drives
      @attached = []
    end

    def each(&block)
      @drives.each(&block)
    end

    def create(attrs)
      @attached << attrs
      attrs[:vhd] || attrs[:path]
    end
  end

  class RawApiVhds
    attr_reader :created

    def initialize
      @created = []
    end

    def create(attrs)
      vhd = RawApiVhd.new(attrs[:basename], attrs[:path])
      @created << { attrs: attrs, vhd: vhd }
      vhd
    end
  end

  class RawApiVhd
    attr_reader :path, :basename

    def initialize(basename, path)
      @basename = basename
      # The real model composes a path from the machine's folder; the double
      # answers exactly what the walk gave it — nil where it gave none.
      @path = path
    end
  end

  class RawApiServers
    attr_reader :built

    def new(attributes = nil)
      @built = RawApiVm.new(attributes)
    end

    # The compound's rehydrate: the answer's rows become the machine model.
    def load(rows)
      Array(rows).map { |row| RawApiVm.new(row) }
    end
  end

  # The compound-era machine's adapter collection: empty — a create's NICs
  # ride the compound payload, not a post-create read.
  class RawApiNetworkAdapters
    def all(_opts = {})
      []
    end
  end

  class RawApiInterfaces
    def new(attributes = nil)
      Fog::Hyperv::Compute::NetworkAdapter.new(attributes)
    end
  end

  class RawApiFog
    attr_reader :servers, :compound_calls

    def initialize
      @servers = RawApiServers.new
      @compound_calls = []
    end

    # The compound create: one call composes the whole machine; the payload
    # is where the create's settings land now.
    def new_vm_compound(**attrs)
      @compound_calls << attrs
      { vm: { id: 'raw-guid', name: attrs[:name], state: 'Off' },
        network_adapters: [], hard_drives: [], role_added: false }
    end

    # vm_instance_defaults asks it, exactly as the real client answers.
    def interfaces
      @interfaces ||= RawApiInterfaces.new
    end
  end

  # The grow leg's doubles: the batch size read's WinRM surface (records
  # every script, answers the canned output or raises wholesale), the VHD
  # the grow writes (records the size and the save instead of sending them),
  # and the CR's logger seam (records the warnings the skip and the fallback
  # emit).
  class GrowService
    attr_reader :calls, :nil_result

    def initialize(stdout: '', error: nil, nil_result: false)
      @stdout = stdout
      @error = error
      @nil_result = nil_result
      @calls = []
    end

    def run_cmd(script, **_options)
      @calls << script
      raise @error if @error

      nil_result ? nil : GrowResult.new(@stdout)
    end
  end

  class GrowResult
    attr_reader :stdout

    def initialize(stdout)
      @stdout = stdout
    end
  end

  class GrowVhd
    attr_reader :size, :writes, :saves

    def initialize(size)
      @size = size
      @writes = []
      @saves = 0
    end

    def size=(value)
      @writes << value
      @size = value
    end

    def save
      @saves += 1
    end
  end

  class GrowLogger
    attr_reader :warns

    def initialize
      @warns = []
    end

    def warn(message)
      @warns << message.to_s
    end

    def debug(_message = nil)
      nil
    end

    def info(_message = nil)
      nil
    end

    def error(_message = nil)
      nil
    end
  end

  def build_cr(fog: RawApiFog.new)
    cr = ForemanHyperv::Hyperv.new(name: 'test-cr', url: CR_URL, user: 'u', password: 'p')
    cr.stubs(:client).returns(fog)
    cr.stubs(:hypervisor).returns(stub('hypervisor', name: HOST, virtual_machine_path: 'C:\VMs'))
    cr.stubs(:test_connection)
    cr.stubs(:validate_interfaces)
    cr.stubs(:validate_volumes)
    cr.stubs(:validate_placement!)
    cr.stubs(:update_interfaces)
    cr.stubs(:update_volumes)
    [cr, fog]
  end

  # Stand-alone create args carrying the raw-API flags: strings exactly as a
  # console sends them, no foreman_firmware.
  def raw_create_attrs(extra = {})
    { name: 'raw-api-row', start: '0', generation: 2,
      memory_startup: '512', memory_minimum: '0', memory_maximum: '0',
      processor_count: '1', dynamic_memory_enabled: '0' }.merge(extra)
  end

  def standalone_create(cr)
    cr.stubs(:cluster_named).returns(nil)
    cr.stubs(:placement_storage).returns(nil)
  end

  # ---- 1. the Secure-Boot writer casts the submitted flag ------------------

  def test_a_string_zero_turns_secure_boot_off_through_the_shipped_writer
    vm = RawApiVm.new({ generation: 2 }, persisted: true)

    vm.secure_boot_enabled = '0'

    assert_equal :Off, vm.firmware.secure_boot,
                 "'0' is the string a console sends for off; truthiness called it On and the " \
                 'endpoint booted Secure Boot on a machine that asked out of it'
    assert_equal 1, vm.firmware.saves, 'the cast verb still rides the same single Set-VMFirmware save'
    assert_not vm.secure_boot_enabled, 'the getter reads the machine back off'
  end

  def test_every_spelling_of_the_flag_lands_where_its_cast_lands
    { '0' => :Off, 'false' => :Off, false => :Off, nil => :Off,
      '1' => :On, 'true' => :On, true => :On }.each do |submitted, verb|
      vm = RawApiVm.new({ generation: 2 }, persisted: true)
      vm.secure_boot_enabled = submitted
      assert_equal verb, vm.firmware.secure_boot, "#{submitted.inspect} must write #{verb}"
      assert_equal 1, vm.firmware.saves, "#{submitted.inspect} must reach the endpoint once"
    end
  end

  def test_the_writer_still_moves_nothing_on_a_bios_or_unborn_machine
    # The doubles' firmware recorders start UNSpawned (nil) here, unlike the
    # ride-shaped doubles elsewhere: nil-vs-written is what proves the
    # guard, and saves==0 is the silent-no-op-proof pin beside it.
    bios = RawApiVm.new({ generation: 1 }, persisted: true, firmware: nil)
    bios.secure_boot_enabled = '1'
    assert_nil bios.firmware.secure_boot,
               'Secure Boot is a UEFI setting: a BIOS machine is not touched'
    assert_equal 0, bios.firmware.saves

    unborn = RawApiVm.new({ generation: 2 }, persisted: false, firmware: nil)
    unborn.secure_boot_enabled = '0'
    assert_nil unborn.firmware.secure_boot,
               'a model the host has not answered yet has nothing to write to'
    assert_equal 0, unborn.firmware.saves
  end

  # ---- 2. the create path rides the flag to the endpoint --------------------

  def test_a_raw_create_asking_for_secure_boot_off_rides_the_compound_payload
    fog = RawApiFog.new
    cr, = build_cr(fog: fog)
    standalone_create(cr)

    cr.create_vm(raw_create_attrs(secure_boot_enabled: '0'))

    payload = fog.compound_calls.last
    assert_equal 2, payload[:generation], 'the double rode the create as a Gen-2 machine'
    assert_equal false, payload[:firmware_secure_boot],
                 'the create handed the compound the raw 0; the cast lands in the payload — the ' \
                 'endpoint verb for a create that asked out of Secure Boot is EnableSecureBoot Off'
  end

  # ---- 3. a bare secure_boot_enabled edit writes ---------------------------

  def save_attrs(vm, extra = {})
    { vm: vm, memory_startup: 2_147_483_648, memory_minimum: 1_073_741_824,
      memory_maximum: 4_294_967_296, processor_count: 2, dynamic_memory_enabled: '0' }.merge(extra)
  end

  def call_save_vm(cr, vm_attrs)
    cr.stubs(:find_vm_for_change).returns(vm_attrs[:vm])
    cr.save_vm(UUID, vm_attrs.except(:vm))
  end

  def test_a_bare_secure_boot_edit_reaches_the_endpoint
    vm = RawApiVm.new({ generation: 2 }, persisted: true)
    cr, = build_cr

    call_save_vm(cr, save_attrs(vm, secure_boot_enabled: '0'))

    assert_equal :Off, vm.firmware.secure_boot,
                 'the old gate required the form firmware selector, so a bare flag answered ' \
                 '200 and wrote nothing; the key is the request now'
    assert_equal 1, vm.firmware.saves
  end

  def test_an_explicit_null_names_off_through_the_same_door
    vm = RawApiVm.new({ generation: 2 }, persisted: true, firmware: nil)
    cr, = build_cr

    call_save_vm(cr, save_attrs(vm, secure_boot_enabled: nil))

    assert_equal :Off, vm.firmware.secure_boot,
                 'the key is present and its value casts off — the shared reading, pinned on ' \
                 'the save path beside the setter matrix'
    assert_equal 1, vm.firmware.saves
  end

  # ---- 6. the TPM flag answers the caller's spelling (edit half) ----------------

  def test_a_real_boolean_tpm_edit_writes_on
    vm = RawApiVm.new({ generation: 2 }, persisted: true)
    cr, = build_cr

    call_save_vm(cr, save_attrs(vm, tpm_enabled: true))

    assert_equal true, vm.security.tpm_enabled,
                 'the string comparison answered false for a real Boolean and drove fog into ' \
                 'disable_vm_tpm — a security feature turning itself off on an honest edit'
    assert_equal :new, vm.security.key_protector, 'a TPM on with no protector gets one'
    assert_equal 1, vm.security.saves
  end

  def test_every_false_spelling_disables_tpm_through_the_same_door
    [false, '0'].each do |spelling|
      vm = RawApiVm.new({ generation: 2 }, persisted: true)
      cr, = build_cr

      call_save_vm(cr, save_attrs(vm, tpm_enabled: spelling))

      assert_equal false, vm.security.tpm_enabled, "#{spelling.inspect} must disable"
      assert_nil vm.security.key_protector, 'a disable does not mint a protector'
      assert_equal 1, vm.security.saves
    end
  end

  # An unchanged ask is not a write: the security save is its own wire call,
  # and an edit that repeats the machine's answer must not pay it — nor mint
  # a key protector the machine already holds.
  def test_an_unchanged_tpm_edit_makes_no_security_write
    vm = RawApiVm.new({ generation: 2 }, persisted: true)
    vm.security.tpm_enabled = true
    cr, = build_cr

    call_save_vm(cr, save_attrs(vm, tpm_enabled: 'true'))

    assert_equal true, vm.security.tpm_enabled
    assert_equal 0, vm.security.saves, 'the same answer repeated writes nothing'
    assert_nil vm.security.key_protector, 'and mints no protector'
  end

  def test_an_unchanged_tpm_disable_edit_makes_no_security_write
    vm = RawApiVm.new({ generation: 2 }, persisted: true)
    vm.security.tpm_enabled = false
    cr, = build_cr

    call_save_vm(cr, save_attrs(vm, tpm_enabled: '0'))

    assert_equal false, vm.security.tpm_enabled
    assert_equal 0, vm.security.saves, 'the disable the machine already holds is not re-written'
  end

  def test_an_absent_tpm_key_never_touches_security
    vm = RawApiVm.new({ generation: 2 }, persisted: true)
    cr, = build_cr

    call_save_vm(cr, save_attrs(vm))

    assert_nil vm.security.tpm_enabled
    assert_equal 0, vm.security.saves, 'an edit that never names the flag must not write it'
  end

  # ---- 7. the volume basename gate (edit half) -----------------------------------

  def test_an_edit_refuses_a_traversing_volume_basename
    vm = RawApiVm.new({ generation: 2 }, persisted: true)
    cr, = build_cr
    cr.unstub(:validate_volumes)

    error = assert_raises(Foreman::Exception) do
      call_save_vm(cr, save_attrs(vm, volumes_attributes: { '0' => { basename: '..\\..\\evil',
                                                                     size_bytes: 1024 } }))
    end

    assert_includes error.message, 'plain file name'
  end

  def test_an_edit_still_accepts_an_fqdn_named_volume
    vm = RawApiVm.new({ generation: 2 }, persisted: true)
    cr, = build_cr
    cr.unstub(:validate_volumes)

    result = call_save_vm(cr, save_attrs(vm, volumes_attributes: { '0' => { basename: 'web01.example.com-disk1',
                                                                            size_bytes: 1024 } }))

    assert_same vm, result, 'the guard refuses traversal, not honest dots'
  end

  # ---- 7a. the volume walk: the row's own CSV, and the drive that is not there --

  # build_cr stubs both volume builders; these tests unstub one and let the
  # shipped walk meet the recording doubles. The cluster reads are stubbed at
  # their seam: validate_placement! has already refused what the cluster does
  # not offer, so the builders meet the offered list directly.
  def volume_cr(_vm, offered: [])
    cr, = build_cr
    cr.unstub(:update_volumes)
    cr.stubs(:storage_roots).returns([])
    cr.stubs(:batch_vhd_sizes).returns({})
    cr.stubs(:endpoint_cluster).returns(stub('cluster', name: 'mock-cluster'))
    cr.stubs(:placement_storage_domains).returns([offered, []])
    cr
  end

  def test_a_removal_of_a_drive_the_machine_does_not_carry_is_already_satisfied
    vm = RawApiVm.new({ name: 'raw-api-row', generation: 2 }, persisted: true)
    cr = volume_cr(vm)

    call_save_vm(cr, save_attrs(vm, volumes_attributes: { '0' => { id: GHOST_GUID, _delete: '1',
                                                                   basename: 'disk-a', size_bytes: 1 } }))

    assert_empty vm.vhds.created, 'a removal builds nothing'
  end

  def test_every_removal_flag_of_an_api_row_removes_the_disk_and_adds_none
    [{ _delete: true }, { _delete: 'true' }, { _delete: 1 }, { _delete: '1' }, { _destroy: true }].each do |flag|
      vm = RawApiVm.new({ name: 'raw-api-row', generation: 2 }, persisted: true)
      drive = stub('drive', id: GHOST_GUID, path: 'C:\\VMs\\raw-api-row\\disk-a.vhdx')
      vm.hard_drives = RawApiHardDrives.new([drive])
      cr = volume_cr(vm)
      cr.stubs(:folder_deletion_path).returns(nil)
      cr.stubs(:drive_deletion_allowed?).returns(true)
      drive.expects(:destroy).with(underlying: true).once

      call_save_vm(cr, save_attrs(vm, volumes_attributes: { '0' => { id: GHOST_GUID, **flag },
                                                            '1' => { basename: 'disk-b', size_bytes: 1, **flag } }))

      assert_empty vm.vhds.created, flag.inspect
    end
  end

  def test_a_disk_row_that_is_kept_is_never_read_as_a_removal
    cr, = build_cr
    [false, 'false', 0, '0', '', nil].each do |flag|
      rows = cr.send(:nested_attributes_for, :volumes, { '0' => { id: GHOST_GUID, _delete: flag } })

      assert_equal 1, rows.size
      assert_not_equal '1', rows.first[:_delete], flag.inspect
    end
  end

  # Get-VHD -Path reads [1] as a wildcard.
  def test_the_size_read_escapes_a_path_with_brackets
    cr, = build_cr
    service = mock('service')
    escaped = 'Get-VHD -Path ([Management.Automation.WildcardPattern]::Escape($p))'
    service.expects(:run_cmd).with { |script, **| script.include?(escaped) }
           .returns(stub(stdout: "C:\\VMs\\data[1].vhdx|1073741824\n"))

    sizes = cr.send(:batch_vhd_sizes, stub(name: 'vm', service: service), ['C:\\VMs\\data[1].vhdx'])

    assert_equal({ 'c:\\vms\\data[1].vhdx' => 1.gigabyte }, sizes)
  end

  def test_a_resize_of_a_drive_the_machine_does_not_carry_refuses_clearly
    vm = RawApiVm.new({ name: 'raw-api-row', generation: 2 }, persisted: true)
    cr = volume_cr(vm)

    error = assert_raises(ForemanHyperv::OperationRefused) do
      call_save_vm(cr, save_attrs(vm, volumes_attributes: { '0' => { id: GHOST_GUID,
                                                                     basename: 'disk-a', size_bytes: 2 } }))
    end

    assert_includes error.message, GHOST_GUID,
                    'the refusal names the row the machine does not carry; nil.path used to crash first'
  end

  def test_an_edit_adding_a_disk_places_it_on_the_csv_the_row_names
    vm = RawApiVm.new({ name: 'raw-api-row', generation: 2 }, persisted: true)
    cr = volume_cr(vm, offered: [ForemanHyperv::Hyperv::ApiStorageDomain.new('Volume2', VOL2, 0, 0, nil)])

    call_save_vm(cr, save_attrs(vm, volumes_attributes: { '0' => { basename: 'disk-b',
                                                                   size_bytes: 2_147_483_648,
                                                                   datastore: VOL2 } }))

    created = vm.vhds.created
    assert_equal 1, created.size, 'the walk builds the disk the row names'
    assert_equal [VOL2, vm.name, 'disk-b.vhdx'].join('\\'), created.first[:attrs][:path],
                 'an existing machine carries no placement folder: without the row\'s own CSV ' \
                 'the disk lands on node-local default storage'
  end

  def test_an_edit_adding_a_disk_without_a_csv_uses_the_machines_cluster_folder
    vm = RawApiVm.new({ name: 'raw-api-row', generation: 2 }, persisted: true)
    vm.path = [VOL1, vm.name].join('\\')
    cr = volume_cr(vm)

    call_save_vm(cr, save_attrs(vm, volumes_attributes: { '0' => { basename: 'disk-b',
                                                                   size_bytes: 2_147_483_648 } }))

    created = vm.vhds.created
    assert_equal 1, created.size, 'the walk builds the disk the row names'
    assert_equal [VOL1, vm.name, 'disk-b.vhdx'].join('\\'), created.first[:attrs][:path],
                 'without a row CSV the disk stays in the machine\'s own ClusterStorage folder'
  end

  def test_a_create_places_each_disk_on_the_csv_its_own_row_names
    fog = RawApiFog.new
    cr, = build_cr(fog: fog)
    cr.stubs(:endpoint_cluster).returns(stub('cluster', name: 'mock-cluster'))
    cr.stubs(:placement_storage_domains).returns(
      [[ForemanHyperv::Hyperv::ApiStorageDomain.new('Volume1', VOL1, 0, 0, nil),
        ForemanHyperv::Hyperv::ApiStorageDomain.new('Volume2', VOL2, 0, 0, nil)], []]
    )
    standalone_create(cr)

    vm = cr.create_vm(raw_create_attrs(volumes_attributes: {
                                         '0' => { basename: 'disk-a', size_bytes: '1073741824', datastore: VOL1 },
                                         '1' => { basename: 'disk-b', size_bytes: '1073741824', datastore: VOL2 }
                                       }))

    rows = fog.compound_calls.last[:hard_drives]
    assert_equal [VOL1, vm.name, 'disk-a.vhdx'].join('\\'), rows[0][:path]
    assert_equal [VOL2, vm.name, 'disk-b.vhdx'].join('\\'), rows[1][:path],
                 'volume 2 used to ride volume 1\'s folder, or the node-local default when no ' \
                 'first volume named a CSV'
  end

  def test_a_create_reads_a_disk_size_that_an_api_client_names_size
    fog = RawApiFog.new
    cr, = build_cr(fog: fog)
    cr.unstub(:validate_volumes)
    standalone_create(cr)

    cr.create_vm(raw_create_attrs(volumes_attributes: { '0' => { basename: 'disk-a', size: '1073741824' } }))

    assert_equal [1_073_741_824], fog.compound_calls.last[:hard_drives].pluck(:size_bytes)
  end

  def test_a_disk_row_gets_both_size_keys_and_the_megabytes_win
    cr, = build_cr
    sizes = ->(row) { cr.send(:nested_attributes_for, :volumes, { '0' => row }).first.values_at(:size, :size_bytes) }

    assert_equal [5, 5], sizes.call({ size: 5 })
    assert_equal [5, 5], sizes.call({ size: '', size_bytes: 5 })
    assert_equal [5, 7], sizes.call({ size: 5, size_bytes: 7 })
    assert_equal [2_097_152, 2_097_152], sizes.call({ size: 5, size_bytes: 7, size_mb: '2' })
    assert_equal [0, 0], sizes.call({ size_mb: 'abc' })
    assert_equal [nil, nil], sizes.call({ size_mb: '' })
  end

  def test_a_disk_row_converts_size_value_and_size_unit_to_bytes
    cr, = build_cr
    sizes = ->(row) { cr.send(:nested_attributes_for, :volumes, { '0' => row }).first.values_at(:size, :size_bytes) }

    assert_equal [524_288_000, 524_288_000], sizes.call({ size_value: '500', size_unit: 'MB' })
    assert_equal [34_359_738_368, 34_359_738_368], sizes.call({ size_value: '32', size_unit: 'GB' })
    assert_equal [1_099_511_627_776, 1_099_511_627_776], sizes.call({ size_value: '1', size_unit: 'TB' })
    assert_equal [1_610_612_736, 1_610_612_736], sizes.call({ size_value: '1.5', size_unit: 'GB' })
    assert_equal [34_359_738_368, 34_359_738_368], sizes.call({ size_value: '32', size_unit: '' })
    assert_equal [0, 0], sizes.call({ size_value: '32', size_unit: 'PB' })
    assert_equal [0, 0], sizes.call({ size_value: 'abc', size_unit: 'GB' })
  end

  def test_an_unchanged_rounded_disk_size_preserves_exact_bytes
    cr, = build_cr
    row = { size_bytes: 100_000_000_000, size_value: '95367.43', size_unit: 'MB' }

    normalized = cr.send(:nested_attributes_for, :volumes, { '0' => row }).first

    assert_equal [100_000_000_000, 100_000_000_000], normalized.values_at(:size, :size_bytes)
  end

  def test_non_decimal_disk_sizes_return_zero_without_bigdecimal_errors
    cr, = build_cr
    sizes = ->(row) { cr.send(:nested_attributes_for, :volumes, { '0' => row }).first.values_at(:size, :size_bytes) }

    %w[1e99999999 Infinity NaN -1].each do |value|
      assert_equal [0, 0], sizes.call({ size_value: value, size_unit: 'GB' }), value
      assert_equal [0, 0], sizes.call({ size_mb: value }), value
    end
    assert_equal [0, 0], sizes.call({ size_value: '65', size_unit: 'TB' })
  end

  def test_a_non_decimal_memory_size_returns_zero_without_bigdecimal_errors
    cr, = build_cr
    attrs = { memory_startup_value: '1e99999999', memory_startup_unit: 'GB' }

    normalized = cr.send(:normalize_memory_size_units!, attrs)

    assert_equal 0, normalized[:memory_startup]
  end

  def test_a_false_service_value_is_refused_by_input_validation
    assert_raises(ForemanHyperv::UnsafeIdentifier) do
      ForemanHyperv::InputValidation.validate_hash!({ service: false })
    end
    assert_nothing_raised { ForemanHyperv::InputValidation.validate_hash!({ path: '', service: nil }) }
  end

  def test_sensitive_transport_paths_are_refused
    cr, = build_cr
    paths = %w[
      /proc/self/environ /sys/kernel /dev/mem /etc/shadow /etc/gshadow
      /etc/foreman/encryption_key /ETC/SHADOW //etc/shadow /etc//shadow
      /etc/./shadow //proc/self/environ
    ]

    paths.each do |path|
      cr.send(:refuse_unless_absolute_path, :hyperv_ca_trust_path, path)
      assert cr.errors[:hyperv_ca_trust_path].any?, path
      cr.errors.clear
    end
  end

  def test_new_volume_uses_hyperv_default_volume_size_setting_in_direct_and_scvmm_modes
    Setting[:hyperv_default_volume_size] = 50
    Setting[:hyperv_default_volume_size_unit] = 'GB'
    vhds = Object.new
    vhds.define_singleton_method(:new) { |attrs = {}| Fog::Hyperv::Compute::Vhd.new(attrs) }

    direct_cr, = build_cr
    direct_cr.client.stubs(:vhds).returns(vhds)
    direct_drive = direct_cr.new_volume
    assert_equal 50 * 1.gigabyte, direct_drive.size_bytes
    assert_equal 50, direct_drive.size_value
    assert_equal 'GB', direct_drive.size_unit
    assert_not_includes direct_drive.attributes.keys, :size_unit

    scvmm_cr, = build_cr
    scvmm_cr.client.stubs(:vhds).returns(vhds)
    scvmm_cr.stubs(:scvmm_management?).returns(true)
    scvmm_drive = scvmm_cr.new_volume
    assert_equal 50 * 1.gigabyte, scvmm_drive.size
    assert_equal 50, scvmm_drive.size_value
    assert_equal 'GB', scvmm_drive.size_unit
    assert_not_includes scvmm_drive.attributes.keys, :size_unit
  end

  def test_new_volume_converts_size_value_without_forwarding_it
    cr, = build_cr
    vhds = Object.new
    vhds.define_singleton_method(:new) { |attrs = {}| Fog::Hyperv::Compute::Vhd.new(attrs) }
    cr.client.stubs(:vhds).returns(vhds)

    drive = cr.new_volume(size_value: '50', size_unit: 'GB')

    assert_equal 50.gigabytes, drive.size_bytes
    assert_not_includes drive.attributes.keys, :size_value
  end

  def test_hard_drive_infers_size_unit_and_value_for_persisted_disks
    tb_drive = Fog::Hyperv::Compute::HardDrive.new(size: 2 * 1.terabyte)
    assert_equal 'TB', tb_drive.size_unit
    assert_equal 2, tb_drive.size_value

    gb_drive = Fog::Hyperv::Compute::HardDrive.new(size: 40 * 1.gigabyte)
    assert_equal 'GB', gb_drive.size_unit
    assert_equal 40, gb_drive.size_value

    mb_drive = Fog::Hyperv::Compute::HardDrive.new(size: 1500 * 1.megabyte)
    assert_equal 'MB', mb_drive.size_unit
    assert_equal 1500, mb_drive.size_value

    direct_vhd = Fog::Hyperv::Compute::Vhd.new(size: 64 * 1.gigabyte)
    direct_drive = Fog::Hyperv::Compute::HardDrive.new(vhd: direct_vhd)
    assert_equal 'GB', direct_drive.size_unit
    assert_equal 64, direct_drive.size_value
  end

  # ---- 7b. the batch size read: one unreadable header must not cost the rest --

  # The batch read is one round trip for every kept disk: each path fails on
  # its own inside the script, so an unreadable header costs that disk its
  # size — and the grow walk skips that disk instead of retrying a lazy read
  # that would fail the same way. A wholesale failure (the nil answer) is the
  # one case that still falls back to the per-disk read.
  def grow_cr(vm, service:, logger:, drives: [])
    cr, = build_cr
    cr.unstub(:update_volumes)
    cr.stubs(:storage_roots).returns([])
    cr.stubs(:endpoint_cluster).returns(stub('cluster', name: 'mock-cluster'))
    cr.stubs(:placement_storage_domains).returns([[], []])
    cr.stubs(:logger).returns(logger)
    vm.stubs(:service).returns(service)
    vm.hard_drives = RawApiHardDrives.new(drives)
    cr
  end

  def test_the_batch_read_answers_every_readable_disk_and_skips_only_the_unreadable_one
    vm = RawApiVm.new({ name: 'raw-api-row', generation: 2 }, persisted: true)
    path_a = [VOL1, vm.name, 'disk-a.vhdx'].join('\\')
    path_b = [VOL1, vm.name, 'disk-b.vhdx'].join('\\')
    current = 1_073_741_824
    requested = 2_147_483_648
    vhd_a = GrowVhd.new(current)
    # The lazy read would block the grow (10 GiB current against 2 GiB
    # asked); only the batch hash's smaller answer lets it through — and the
    # batch answer is the one the walk reads, never the lazy one.
    vhd_b = GrowVhd.new(10 * current)
    drive_a = stub('drive-a', id: DRIVE_A_GUID, path: path_a, vhd: vhd_a)
    drive_b = stub('drive-b', id: DRIVE_B_GUID, path: path_b, vhd: vhd_b)
    service = GrowService.new(stdout: "#{path_b}|#{current}\n")
    logger = GrowLogger.new
    cr = grow_cr(vm, service: service, logger: logger, drives: [drive_a, drive_b])
    volumes = { '0' => { id: DRIVE_A_GUID, basename: 'disk-a', size_bytes: requested },
                '1' => { id: DRIVE_B_GUID, basename: 'disk-b', size_bytes: requested } }

    call_save_vm(cr, save_attrs(vm, volumes_attributes: volumes))

    assert_equal 1, service.calls.size, 'the batch is one round trip, no lazy read per missing disk'
    assert_equal [requested], vhd_b.writes, 'the readable disk grows from the batch answer'
    assert_empty vhd_a.writes, 'the unreadable disk is skipped, not retried'
    assert_equal 0, vhd_a.saves
    assert_equal 1, logger.warns.count { |message| message.include?('Skipping the grow') },
                 'the skip warns once'
    assert(logger.warns.first.include?('disk-a.vhdx'), 'the warning names the disk')
  end

  def test_a_wholesale_batch_failure_falls_back_to_the_per_disk_size
    vm = RawApiVm.new({ name: 'raw-api-row', generation: 2 }, persisted: true)
    path_b = [VOL1, vm.name, 'disk-b.vhdx'].join('\\')
    current = 1_073_741_824
    requested = 2_147_483_648
    vhd_b = GrowVhd.new(current)
    drive_b = stub('drive-b', id: DRIVE_B_GUID, path: path_b, vhd: vhd_b)
    service = GrowService.new(error: RuntimeError.new('the transport failed'))
    logger = GrowLogger.new
    cr = grow_cr(vm, service: service, logger: logger, drives: [drive_b])
    volumes = { '0' => { id: DRIVE_B_GUID, basename: 'disk-b', size_bytes: requested } }

    call_save_vm(cr, save_attrs(vm, volumes_attributes: volumes))

    assert_equal 1, service.calls.size
    assert_equal [requested], vhd_b.writes,
                 'a wholesale failure answers nil: the per-disk read carries the grow'
    assert(logger.warns.any? { |message| message.include?('batch VHD size read failed') },
           'the wholesale failure warns before the fallback')
  end

  # The VLAN list gate: a token past 802.1Q's bounds refuses instead of
  # expanding into a billion-element range, and a malformed token refuses
  # instead of converting to a silent VLAN 0. The bounds are checked before
  # any expansion, so the refusal allocates nothing but the message.
  def test_the_vlan_list_gate_refuses_the_range_that_would_oom_and_the_zero_it_hides
    parse = FogExtensions::Hyperv::NetworkAdapter

    %w[1-999999999 0 4095 abc 20-10 10-20-30].each do |list|
      assert_raises(ForemanHyperv::OperationRefused) { parse.parse_vlan_list(list) }
    end

    assert_equal [10, 20, 21, 22], parse.parse_vlan_list('10, 20-22')
    assert_equal [10, 20, 21, 22], parse.parse_vlan_list([10, '20-22'])
    assert_equal [10, 20], parse.parse_vlan_list([10, 20])
    assert_equal [10], parse.parse_vlan_list('10, ')
    assert_equal [], parse.parse_vlan_list('')
  end

  def test_automatic_firmware_resolves_through_the_pxe_loader_before_the_flag_is_read
    # The 'automatic' selector value, both resolutions: on an EFI-resolving
    # PXE loader the firmware resolves BEFORE generate_secure_boot_settings
    # is asked, so a merged boolean decides and a stale companion flag loses;
    # with nothing to resolve from no settings generate, the submitted flag
    # stands, and the cast is what reads it.
    extra = { foreman_firmware: 'automatic', firmware_type: 'efi', secure_boot_enabled: '1' }
    efi = RawApiVm.new({ generation: 2 }, persisted: true)
    cr, = build_cr
    call_save_vm(cr, save_attrs(efi, extra))
    assert_equal :Off, efi.firmware.secure_boot,
                 'automatic on an EFI loader resolves to plain UEFI; the stale On flag loses'
    assert_equal 1, efi.firmware.saves

    no_loader = { foreman_firmware: 'automatic', secure_boot_enabled: '0' }
    plain = RawApiVm.new({ generation: 2 }, persisted: true, firmware: nil)
    cr2, = build_cr
    call_save_vm(cr2, save_attrs(plain, no_loader))
    assert_equal :Off, plain.firmware.secure_boot,
                 'automatic with nothing to resolve generates no settings: the flag stands, ' \
                 'and the cast reads it off'
    assert_equal 1, plain.firmware.saves
  end

  # Foreman 3.14 to 3.17 take two arguments here, later versions three.
  def test_the_firmware_choice_works_with_both_foreman_signatures
    answer = { firmware: 'efi', secure_boot_enabled: false }
    seen = []
    two = ForemanHyperv::Hyperv.new
    two.define_singleton_method(:process_firmware_attributes) do |firmware, type|
      seen << [firmware, type]
      answer
    end
    three = ForemanHyperv::Hyperv.new
    three.define_singleton_method(:process_firmware_attributes) do |firmware, type, provision_method = nil|
      seen << [firmware, type, provision_method]
      answer
    end

    [two, three].each do |cr|
      attr = cr.send(:apply_firmware_attributes, { foreman_firmware: 'uefi', provision_method: 'build' })
      assert_equal 2, attr[:generation]
    end
    assert_equal [['uefi', ''], ['uefi', '', 'build']], seen
  end

  def test_an_edit_without_the_flag_writes_no_firmware_at_all
    vm = RawApiVm.new({ generation: 2 }, persisted: true)
    cr, = build_cr

    call_save_vm(cr, save_attrs(vm))

    assert_equal :On, vm.firmware.secure_boot,
                 'an edit that names no Secure Boot leaves the machine alone'
    assert_equal 0, vm.firmware.saves
  end

  def test_the_firmware_selector_path_still_decides_secure_boot
    # The form path, byte-unchanged: the merged boolean from the firmware
    # name wins over any stale companion flag (review's F3), so a
    # plain-UEFI edit turns Secure Boot off even carrying the stale On flag,
    # and the Secure-Boot flavour turns it on even carrying the stale off one.
    plain = RawApiVm.new({ generation: 2 }, persisted: true)
    cr, = build_cr
    call_save_vm(cr, save_attrs(plain, foreman_firmware: 'uefi', secure_boot_enabled: '1'))
    assert_equal :Off, plain.firmware.secure_boot, 'the selector says plain UEFI; the stale flag loses'
    assert_equal 1, plain.firmware.saves

    booted = RawApiVm.new({ generation: 2 }, persisted: true)
    cr2, = build_cr
    call_save_vm(cr2, save_attrs(booted, foreman_firmware: 'uefi_secure_boot', secure_boot_enabled: '0'))
    assert_equal :On, booted.firmware.secure_boot, 'the selector says Secure Boot; the stale flag loses'
    assert_equal 1, booted.firmware.saves
  end

  # ---- 4. the documented datastore key survives assignment ------------------

  def test_new_vm_survives_the_datastore_key_and_the_volume_carries_it
    fog = RawApiFog.new
    cr, = build_cr(fog: fog)

    vm = cr.new_vm(raw_create_attrs(
                     volumes_attributes: { '0' => { name: 'disk0', size_bytes: '1073741824', datastore: VOL2 } }
                   ))

    disk = vm.hard_drives.first
    assert_equal VOL2, disk.datastore,
                 'the key died undefined-method before placement was ever asked (traceback ' \
                 '6bf7e44d); placement answers its volume from the request hash and the model ' \
                 'now simply carries what it was given'
  end

  def test_a_raw_create_carrying_the_datastore_and_string_flag_builds
    fog = RawApiFog.new
    cr, = build_cr(fog: fog)
    standalone_create(cr)

    cr.create_vm(raw_create_attrs(
                   secure_boot_enabled: '0',
                   volumes_attributes: { '0' => { basename: 'disk0', size_bytes: '1073741824', datastore: VOL2 } }
                 ))

    # What this row pins is that the create that used to crash now BUILDS:
    # the one compound script composes the machine, the Secure-Boot verb and
    # the disk in the same request — the payload carries the host-root default,
    # the cast flag, and the row as a disk (its CSV folder resolution is the
    # placement suite's pin; this row names no cluster to resolve against).
    payload = fog.compound_calls.last
    assert_equal 'C:\\VMs', payload[:path], 'the stand-alone config fallback rides unchanged'
    assert_equal false, payload[:firmware_secure_boot],
                 'the raw 0 rides the payload cast — the endpoint verb is EnableSecureBoot Off'
    assert_equal 1, payload[:hard_drives].size, 'the datastore-named row still rides the compound'
  end

  def test_the_accessor_rides_the_model_but_fog_never_persists_it
    disk = Fog::Hyperv::Compute::HardDrive.new
    disk.datastore = VOL1

    assert_equal VOL1, disk.datastore
    assert_not_includes Fog::Hyperv::Compute::HardDrive.attributes, :datastore,
                        'not a declared fog attribute: it stays out of every request the model composes'
    assert_not_includes disk.attributes.keys, :datastore, 'and out of the model own attributes hash'
  end

  # ---- 5. a partial edit merges with the machine, not with absence ------------

  def test_a_partial_edit_validates_against_the_machine_and_writes_only_what_it_names
    vm = RawApiVm.new({ name: 'partial-a', generation: 1, memory_startup: 2_147_483_648,
                        processor_count: 4, dynamic_memory_enabled: true,
                        memory_minimum: 1_073_741_824, memory_maximum: 4_294_967_296,
                        notes: 'keep me' }, persisted: true)
    cr, = build_cr
    vm.expects(:processor_count=).never
    vm.expects(:dynamic_memory_enabled=).never
    vm.expects(:memory_minimum=).never
    vm.expects(:memory_maximum=).never

    # One named field, nothing else: the old code raised "VM lacks memory"
    # (the form's fields were simply absent) — completeness now rides the
    # machine's own map, and the machine's memory, CPUs and dynamic-memory
    # setting stand untouched because the submission named none of them.
    call_save_vm(cr, { vm: vm, notes: 'one field' })

    assert_equal 'one field', vm.notes
  end

  def test_a_partial_edit_still_refuses_when_the_machine_itself_cannot_answer_for_memory
    vm = RawApiVm.new({ name: 'partial-b', generation: 1 }, persisted: true)
    cr, = build_cr

    error = assert_raises(Foreman::Exception) { call_save_vm(cr, { vm: vm, notes: 'x' }) }
    assert_includes error.message, 'VM lacks memory',
                    'the merge closes the absent-field gap, not the completeness rule: what the ' \
                    'machine cannot vouch for still refuses rather than boots at zero'
  end

  def test_a_partial_edit_naming_the_dynamic_memory_switch_reads_the_machine_for_its_band
    vm = RawApiVm.new({ name: 'partial-c', generation: 1, memory_startup: 2_147_483_648,
                        processor_count: 2, dynamic_memory_enabled: true,
                        memory_minimum: 1_073_741_824, memory_maximum: 4_294_967_296 }, persisted: true)
    cr, = build_cr

    # The submission turns the switch ON (it already was) and names no band:
    # the machine's own minimum/maximum flow through the gate instead of the
    # to_i of nil — the form would have round-tripped the same numbers.
    call_save_vm(cr, { vm: vm, dynamic_memory_enabled: '1' })

    assert vm.dynamic_memory_enabled
    assert_equal 1_073_741_824, vm.memory_minimum
    assert_equal 4_294_967_296, vm.memory_maximum
  end

  # ---- the boot disc follows its firmware: unnamed is Gen 1, named UEFI is Gen 2 ----

  def test_bootdisk_new_vm_defaults_to_generation_1_when_firmware_is_unnamed
    fog = RawApiFog.new
    cr, = build_cr(fog: fog)

    # Automatic — or no firmware at all — means the product chooses, and for
    # the boot disc it chooses BIOS even when the form carried generation 2.
    vm = cr.new_vm(raw_create_attrs(provision_method: 'bootdisk'))

    assert_equal :BIOS, vm.generation
  end

  def test_bootdisk_new_vm_with_a_named_uefi_firmware_builds_at_generation2
    fog = RawApiFog.new
    cr, = build_cr(fog: fog)

    vm = cr.new_vm(raw_create_attrs(provision_method: 'bootdisk', foreman_firmware: 'uefi'))

    assert_equal :UEFI, vm.generation
    refute vm.new_attributes[:secure_boot_enabled], 'plain UEFI carries no Secure Boot flag'
  end

  def test_named_secure_boot_uefi_bootdisk_builds_at_generation_2_with_the_flag
    fog = RawApiFog.new
    cr, = build_cr(fog: fog)

    vm = cr.new_vm(raw_create_attrs(provision_method: 'bootdisk', foreman_firmware: 'uefi_secure_boot'))

    assert_equal :UEFI, vm.generation
    assert_equal true, vm.new_attributes[:secure_boot_enabled],
                 'the security setting core composes from the firmware rides the build'
  end

  def test_a_named_bios_bootdisk_machine_builds_at_generation1
    fog = RawApiFog.new
    cr, = build_cr(fog: fog)

    vm = cr.new_vm(raw_create_attrs(provision_method: 'bootdisk', foreman_firmware: 'bios'))

    assert_equal :BIOS, vm.generation
  end

  # ---- the flat API edit payload: the keys ride at the top level -------------

  # The edit path read only the nested compute_attributes; a flat REST
  # payload was treated as {} and built a blank NIC instead of updating the
  # named one. The Foreman keys that ride the same payload (identifier,
  # managed, subnet_id) answer no fog setter and pass by untouched.
  def test_a_flat_interface_edit_updates_the_named_adapter
    vm = RawApiVm.new({ generation: 2 }, persisted: true)
    nic = NicRec.new(NIC_GUID)
    adapters = NetworkAdaptersRec.new([nic])
    vm.network_adapters = adapters
    cr, = build_cr
    cr.unstub(:update_interfaces)

    call_save_vm(cr, save_attrs(vm, interfaces_attributes: {
                                  '0' => { identity: NIC_GUID, switch_name: 'vSwitch0',
                                           identifier: 'eth0', managed: 'true', subnet_id: '7' }
                                }))

    assert_equal 'vSwitch0', nic.switch_name, 'the flat payload IS the intent'
    assert_empty adapters.created, 'the named adapter is updated, never duplicated'
    assert_equal 1, nic.saves
  end

  def test_a_new_mac_reaches_a_direct_adapter_and_an_equal_one_is_not_written
    { '00-16-D3-CC-00-2B' => '00-16-D3-CC-00-2B', '00-16-D3-CC-00-1A' => '00:16:d3:cc:00:1a',
      '' => '00:16:d3:cc:00:1a', nil => '00:16:d3:cc:00:1a' }.each do |asked, kept|
      vm = RawApiVm.new({ generation: 2 }, persisted: true)
      nic = NicRec.new(NIC_GUID)
      nic.mac = '00:16:d3:cc:00:1a'
      vm.network_adapters = NetworkAdaptersRec.new([nic])
      cr, = build_cr
      cr.unstub(:update_interfaces)

      call_save_vm(cr, save_attrs(vm, interfaces_attributes: {
                                    '0' => { id: '5', mac: asked, compute_attributes: { identity: NIC_GUID } }
                                  }))

      assert_equal kept, nic.mac, asked.inspect
    end
  end

  # The core mass-assign path receives Foreman's own NIC keys riding the
  # same payload; only the setters the fog models answer are written, and
  # the form's nested compute_attributes shape is unwrapped exactly as the
  # validators read it.
  def test_new_vm_sets_only_the_keys_the_fog_models_answer
    fog = RawApiFog.new
    cr, = build_cr(fog: fog)

    vm = cr.new_vm(raw_create_attrs(
                     interfaces_attributes: {
                       '0' => { switch_name: 'vSwitch0', identifier: 'eth0', managed: 'true',
                                primary: 'true', subnet_id: '7' },
                       '1' => { compute_attributes: { switch_name: 'vSwitch1' }, identifier: 'ignored' }
                     },
                     volumes_attributes: { '0' => { basename: 'disk-a', size_bytes: 1024 } }
                   ))

    assert_equal %w[vSwitch0 vSwitch1], vm.network_adapters.map(&:switch_name),
                 'fog keys land from the flat row and from the nested block; the Foreman-only ' \
                 'keys answer no setter and pass by'
    assert_equal 'disk-a', vm.hard_drives.first.basename
  end

  def test_host_interfaces_attrs_forwards_the_mac_in_each_management_mode
    physical = stub('physical nic', physical?: true, compute_attributes: { identity: 'nic-1' },
                                    ip: nil, ip6: nil, mac: '00:16:d3:cc:00:1a')
    virtual = stub('virtual nic', physical?: false, compute_attributes: {}, ip: nil, ip6: nil,
                                  mac: '00:16:d3:cc:00:2b')
    blank = stub('blank mac nic', physical?: true, compute_attributes: { identity: 'nic-2' },
                                  ip: nil, ip6: nil, mac: '')
    host = stub('host', interfaces: [physical, virtual, blank])

    { false => :mac, true => :registered_mac }.each do |scvmm, key|
      cr, = build_cr
      cr.stubs(:scvmm_management?).returns(scvmm)
      rows = cr.host_interfaces_attrs(host)

      assert_equal %w[0 1], rows.keys, 'only physical interfaces get rows'
      assert_equal '00:16:d3:cc:00:1a', rows['0'][key]
      assert_not rows['0'].key?(scvmm ? :mac : :registered_mac)
      assert_not rows['1'].key?(key), 'a blank MAC adds no key'
    end
  end

  def test_registered_mac_reads_the_rows_mac_with_compute_attributes_present
    cr, = build_cr
    iface = { mac: '00-16-D3-CC-00-2B', compute_attributes: { identity: NIC_GUID } }

    assert_equal '0016D3CC002B', cr.send(:registered_mac, iface)
  end

  # ---- 8. the memory keys an edit actually names -------------------------------

  # The form renders Startup Memory on both create and edit, and
  # update_required? schedules the edit when it changes — yet save_vm never
  # assigned it: the edit answered 200 and the machine kept the old value.
  # The bounds rode inside the dynamic-memory flag's gate, so a partial API
  # edit naming them without repeating the flag did nothing at all.
  def test_a_startup_memory_edit_reaches_the_machine
    vm = RawApiVm.new({ generation: 2, memory_startup: 536_870_912 }, persisted: true)
    cr, = build_cr

    call_save_vm(cr, save_attrs(vm, memory_startup: 1_073_741_824))

    assert_equal 1_073_741_824, vm.memory_startup,
                 'the key was scheduled, validated and answered 200 — and never written'
  end

  def test_memory_value_and_unit_fields_convert_to_bytes_on_save_and_diff
    vm = RawApiVm.new({ generation: 2, memory_startup: 2.gigabytes }, persisted: true)
    cr, = build_cr

    old_attrs = { memory_startup: 2.gigabytes }
    same_form = { memory_startup_value: '2', memory_startup_unit: 'GB' }
    changed_form = { memory_startup_value: '4', memory_startup_unit: 'GB' }

    assert_not cr.update_required?(old_attrs, same_form), 'unchanged GB value answers no update'
    assert cr.update_required?(old_attrs, changed_form), 'changed GB value schedules update'

    call_save_vm(cr, save_attrs(vm, memory_startup_value: '4', memory_startup_unit: 'GB',
                                    dynamic_memory_enabled: '1',
                                    memory_minimum_value: '512', memory_minimum_unit: 'MB',
                                    memory_maximum_value: '1', memory_maximum_unit: 'TB')
                           .except(:memory_startup))

    assert_equal 4.gigabytes, vm.memory_startup
    assert_equal 512.megabytes, vm.memory_minimum
    assert_equal 1.terabyte, vm.memory_maximum
  end

  def test_a_startup_memory_outside_the_bounds_is_refused_before_anything_changes
    { memory_minimum: 3_221_225_472, memory_maximum: 1_610_612_736 }.each do |bound, bytes|
      vm = RawApiVm.new({ generation: 2 }, persisted: true)
      cr, = build_cr

      error = assert_raises(ForemanHyperv::OperationRefused, bound) do
        call_save_vm(cr, save_attrs(vm, { dynamic_memory_enabled: '1', bound => bytes }))
      end
      assert_includes error.message, 'startup memory'
      assert_nil vm.dynamic_memory_enabled
    end
  end

  def test_a_dynamic_memory_toggle_still_writes_both_bounds
    vm = RawApiVm.new({ generation: 2 }, persisted: true)
    cr, = build_cr

    call_save_vm(cr, save_attrs(vm, dynamic_memory_enabled: '1',
                                    memory_minimum: 1_073_741_824, memory_maximum: 4_294_967_296))

    assert_equal true, vm.dynamic_memory_enabled
    assert_equal 1_073_741_824, vm.memory_minimum
    assert_equal 4_294_967_296, vm.memory_maximum
  end

  def test_bounds_named_without_the_flag_still_write_on_a_dynamic_machine
    vm = RawApiVm.new({ generation: 2, dynamic_memory_enabled: true, memory_minimum: 536_870_912 }, persisted: true)
    cr, = build_cr

    call_save_vm(cr, save_attrs(vm, memory_maximum: 8_589_934_592)
                           .except(:dynamic_memory_enabled, :memory_minimum))

    assert_equal 8_589_934_592, vm.memory_maximum,
                 'the partial API edit named the bound; the flag it did not repeat ' \
                 'must not silence it'
    assert_equal 536_870_912, vm.memory_minimum, 'the bound not named keeps its answer'
  end

  # ---- 9. the fog row the change-detect compares -------------------------------

  # The extension's compute_attributes is what the endpoint side of
  # update_required? carries. Fog's own VLAN keys are operation_mode and
  # private_vlan_mode; slicing them by the wire names always dropped them, so
  # the old side never carried a VLAN mode and a mode switch had nothing to
  # compare against. The readers are the nil-normalised truth, and the row
  # answers the identity the form's hidden field addresses it by.
  def test_the_fog_row_carries_the_vlan_readers_and_the_identity
    nic = Fog::Hyperv::Compute::NetworkAdapter.new(id: 'nic-guid-9', switch_id: 'guid-1')
    # The endpoint-loaded row answers its own id as the identity; the VLAN
    # block builds without a service call for a row that was never listed.
    nic.stubs(:persisted?).returns(false)
    nic.vlan_operation_mode = 'Access'
    nic.access_vlan_id = 100

    attrs = nic.compute_attributes

    assert_equal 'nic-guid-9', attrs[:identity], 'the row addresses itself the way the form does'
    assert_equal :Access, attrs[:vlan_operation_mode], 'the mode the wire never held, now carried'
    assert_equal 100, attrs[:access_vlan_id]
    assert_nil attrs[:vlan_private_mode], 'a nil reader stays out of the compacted row'
    assert_equal 'guid-1', attrs[:switch_id]
  end

  # ---- 10. update_required?: the change-detect core queues on ------------------

  # The intersection is deliberate: the form's own keys (identifier, managed,
  # subnet_id, the disabled MAC field) exist on the submission only, and a
  # union would schedule an update for every edit. What the walk must read is
  # the fog vocabulary both sides hold — and the rows the old side now
  # carries, nested the way the form nests them.
  def test_update_required_reads_every_removal_flag_of_a_disk
    cr, = build_cr
    old = { volumes_attributes: { '0' => { id: '1', basename: 'disk-a' } } }

    ['1', true, 'true', 1].each do |flag|
      removed = { volumes_attributes: { '0' => { id: '1', _delete: flag } } }
      unborn = { volumes_attributes: { '1' => { basename: 'disk-b', _delete: flag } } }

      assert cr.update_required?(old, removed), flag.inspect
      assert_not cr.update_required?(old, unborn), 'a new row that is removed again changes nothing'
    end
    kept = { volumes_attributes: { '0' => { id: '1', _delete: false } } }
    assert_not cr.update_required?(old, kept)
  end

  def test_update_required_reads_every_removal_flag_of_an_adapter
    cr, = build_cr
    old = { interfaces_attributes: { '0' => { compute_attributes: { identity: 'nic-1' } } } }

    ['1', true, 'true', 1].each do |flag|
      [{ id: '5' }, { identity: 'nic-1' }, { compute_attributes: { identity: 'nic-1' } }].each do |row|
        assert cr.update_required?(old, { interfaces_attributes: { '0' => { **row, _destroy: flag } } }),
               [row, flag].inspect
      end
      unborn = { interfaces_attributes: { '1' => { _destroy: flag, compute_attributes: {} } } }
      assert_not cr.update_required?(old, unborn), 'a new row that is removed again changes nothing'
    end
    kept = { interfaces_attributes: { '0' => { id: '5', _destroy: false } } }
    assert_not cr.update_required?(old, kept)
  end

  def test_update_required_reads_a_resize_under_the_other_size_key
    cr, = build_cr
    row = ->(key, size) { { volumes_attributes: { '0' => { id: '1', key => size } } } }

    %i[size size_bytes].permutation(2) do |stored, sent|
      assert cr.update_required?(row.call(stored, 1_073_741_824), row.call(sent, '2147483648')), sent.inspect
      assert_not cr.update_required?(row.call(stored, 1_073_741_824), row.call(sent, '1073741824')), sent.inspect
    end
  end

  def test_update_required_reads_a_resize_the_top_arms_cannot_see
    cr, = build_cr
    old = { volumes_attributes: { '0' => { id: '1', basename: 'disk-a', size_bytes: 1_073_741_824 } } }
    new = { volumes_attributes: { '0' => { id: '1', basename: 'disk-a', size_bytes: 2_147_483_648 } } }

    assert cr.update_required?(old, new),
           'a resize is a fog-vocabulary change on a key both sides hold'
    assert_not cr.update_required?(old, old), 'unchanged answers no'
  end

  # The submission's MAC vocabulary is :registered_mac; the VM-side row
  # answers :mac. The fold makes a MAC-only edit diff — normalized on both
  # sides, so another spelling of the same address never does, and a blank
  # ask folds nothing.
  def test_update_required_folds_the_registered_mac_onto_the_row_mac
    cr, = build_cr
    old = { interfaces_attributes: { '0' => { id: 'nic-1', compute_attributes: {},
                                              mac: '00:16:d3:cc:00:1a' } } }
    changed = { interfaces_attributes: { '0' => { id: 'nic-1', compute_attributes: {},
                                                  registered_mac: '00-16-D3-CC-00-2B' } } }
    same = { interfaces_attributes: { '0' => { id: 'nic-1', compute_attributes: {},
                                               registered_mac: '00:16:D3:CC:00:1A' } } }
    blank = { interfaces_attributes: { '0' => { id: 'nic-1', compute_attributes: {} } } }

    assert cr.update_required?(old, changed), 'a MAC-only edit schedules the update'
    assert_not cr.update_required?(old, same), 'another spelling of the same address never does'
    assert_not cr.update_required?(old, blank), 'a blank ask folds nothing'
  end

  def test_update_required_sees_a_new_mac_of_a_direct_adapter
    cr, = build_cr
    adapter = Fog::Hyperv::Compute::NetworkAdapter.new(id: 'nic-1', mac_address: '0016D3CC001A')
    adapter.stubs(:compute_attributes).returns({ identity: 'nic-1' })
    old = cr.send(:set_vm_interfaces_attributes, stub('vm', interfaces: [adapter]), {})
    row = ->(mac) { { interfaces_attributes: { '0' => { id: '5', mac: mac, identity: 'nic-1' } } } }

    assert cr.update_required?(old, row.call('00:16:d3:cc:00:2b'))
    assert_not cr.update_required?(old, row.call('00-16-D3-CC-00-1A')), 'another spelling is no change'
    assert_not cr.update_required?(old, row.call('')), 'a blank field is no change'
  end

  def test_update_required_sees_a_dynamic_adapter_that_holds_the_right_mac
    cr, = build_cr
    old = lambda do |type|
      { interfaces_attributes: { '0' => { mac: '00:16:d3:cc:00:1a',
                                          compute_attributes: { identity: 'nic-1', mac_address_type: type } } } }
    end
    form = { interfaces_attributes: { '0' => { id: '5', stored_mac: '00:16:d3:cc:00:1a',
                                               compute_attributes: { identity: 'nic-1' } } } }

    assert cr.update_required?(old.call('Dynamic'), form), 'the save makes the adapter static'
    assert_not cr.update_required?(old.call('Static'), form)
    assert_not cr.update_required?(old.call(nil), form), 'a direct machine has no type'

    flat = { interfaces_attributes: { '0' => { id: '5', registered_mac: '00:16:d3:cc:00:1a', identity: 'nic-1' } } }
    assert cr.update_required?(old.call('Dynamic'), flat), 'an API row may name the adapter at the top level'
  end

  def test_update_required_reads_a_nested_vlan_mode_switch
    cr, = build_cr
    old_nested = { switch_id: 'guid-1', identity: 'nic-1', vlan_operation_mode: :Access }
    new_nested = { switch_id: 'guid-1', identity: 'nic-1', vlan_operation_mode: 'Untagged' }
    # The submitted rows carry the row id and destroy flag the form's hidden
    # layout always renders, which keeps the top-level add/remove arms quiet
    # and isolates the deep comparison the mode key now rides.
    old = { interfaces_attributes: { '0' => { compute_attributes: old_nested } } }
    new = { interfaces_attributes: { '0' => { id: 'nic-1', _destroy: '0',
                                              compute_attributes: new_nested } } }
    same = { interfaces_attributes: { '0' => { id: 'nic-1', _destroy: '0',
                                               compute_attributes: old_nested.dup } } }

    assert cr.update_required?(old, new),
           'Access -> Untagged: the mode key rides the old row now, and the switch is scheduled'
    assert_not cr.update_required?(old, same), 'unchanged answers no'
  end

  def test_update_required_ignores_the_keys_one_side_holds_alone
    cr, = build_cr
    # The form's own row keys (identifier, name, managed, the disabled MAC
    # field) exist on the submission only, and the endpoint's row id exists
    # on the old side only. The intersection compares what both hold — a
    # union here would schedule an update for every edit.
    old_nested = { switch_id: 'guid-1', vlan_operation_mode: 'Access' }
    new_nested = { switch_id: 'guid-1', vlan_operation_mode: 'Access' }
    old = { interfaces_attributes: { '0' => { compute_attributes: old_nested } } }
    submitted = { id: 'nic-1', _destroy: '0', identifier: 'nic0', name: 'web01',
                  managed: true, compute_attributes: new_nested }
    new = { interfaces_attributes: { '0' => submitted } }

    assert_not cr.update_required?(old, new),
               'one-sided keys never fire the comparison'
  end

  def test_update_required_reads_a_key_populated_from_nil
    cr, = build_cr

    assert cr.update_required?({ notes: nil }, { notes: 'web tier' }),
           'a key both sides hold compares nil against the answer'
    assert cr.update_required?({ preferred_owners: nil }, { preferred_owners: ['node1'] }),
           'the array answers too'
    assert_not cr.update_required?({ notes: 'web tier' }, { notes: 'web tier' }),
               'and equality still answers no'
  end

  # An unrelated edit is a re-spelling, not a change: the form re-renders the
  # machine's own answers as strings, and the comparison reads the typed
  # values as equal — an edit repeating what the machine already answered
  # schedules nothing, and the save path is never dialed.
  def test_an_edit_that_repeats_the_machine_answers_asks_for_no_update
    cr, = build_cr
    old = { memory_startup: 2048, processor_count: 2, dynamic_memory_enabled: true, notes: 'web tier' }
    new = { memory_startup: '2048', processor_count: '2', dynamic_memory_enabled: 'true', notes: 'web tier' }

    assert_not cr.update_required?(old, new),
               'a re-spelled repeat of the machine\'s own answers is no edit'
  end

  def test_hard_drive_and_server_round_trip_wave1_attributes
    drive = Fog::Hyperv::Compute::HardDrive.new(
      id: 'd1', controller_type: 'SCSI', controller_number: 0, controller_location: 1
    )
    attrs = drive.compute_attributes
    assert_equal :SCSI, attrs[:controller_type]
    assert_equal 0, attrs[:controller_number]
    assert_equal 1, attrs[:controller_location]

    server = Fog::Hyperv::Compute::Server.new(
      name: 'vm1', automatic_start_action: 'StartIfRunning',
      automatic_stop_action: 'ShutDown', expose_virtualization_extensions: true
    )
    assert_equal :NetworkAdapter, server.boot_device
    server.boot_device = :VHD
    assert_equal :VHD, server.boot_device
    assert_equal :VHD, server.compute_attributes[:boot_device]
    assert_equal 'StartIfRunning', server.compute_attributes[:automatic_start_action]
    assert_equal 'ShutDown', server.compute_attributes[:automatic_stop_action]
    assert_equal true, server.compute_attributes[:expose_virtualization_extensions]
  end

  def test_available_resource_pools_accepts_optional_cluster_id
    cr, = build_cr
    assert_equal [], cr.available_resource_pools
    assert_equal [], cr.available_resource_pools('cluster-1')
  end
end
