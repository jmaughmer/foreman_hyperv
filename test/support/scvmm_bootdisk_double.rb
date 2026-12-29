# frozen_string_literal: true

# The fog world the SCVMM hybrid bootdisk suite shares: a control-plane
# double (the primary client — the refresh and power verbs, recorded) and a
# node-client double (the data plane — the bootdisk compounds, recorded with
# the computer_name each rides). Explicit doubles over mocha block-stubs:
# the calls are counted, not inferred. The machine double scripts the fog
# model's MEASURED shape the ride reads, and a start that rides the control
# plane's power verb exactly as fog's model dispatch routes it (the suite's
# signature gate pins the real shapes).
module TestSupport
  class ScvmmBootdiskControlDouble
    REQUESTS = %i[refresh_scvmm_vm start_scvmm_vm].freeze

    attr_reader :calls

    def initialize(answers = {})
      @answers = answers
      @calls = []
    end

    REQUESTS.each do |request|
      define_method(request) do |**kwargs|
        @calls << [request, kwargs]
        answer = @answers.fetch(request, {})
        raise answer if answer.is_a?(Exception)

        answer
      end
    end

    def call_count(request)
      @calls.count { |(name, _)| name == request }
    end

    def last_kwargs(request)
      @calls.reverse_each.find { |(name, _)| name == request }&.last
    end

    # The verb names the control plane received, in order — the boot-order
    # posture pin: the plugin composes no write of its own, so the recorded
    # vocabulary is the frozen refresh/read verbs and nothing else.
    def verb_names
      @calls.map(&:first)
    end
  end

  # The node's data-plane client: the bootdisk compounds, each recorded with
  # the computer_name it rides (the suite pins the ride dials the OWNING
  # node, never the endpoint). dvd_rows carries fog's MEASURED live answers:
  # nil (no drive), one bare Hash, or an Array of Hashes.
  class ScvmmBootdiskNodeDouble
    attr_reader :calls
    attr_accessor :dvd_rows, :secure_boot

    def initialize(dvd_rows: nil, fetch_answer: nil)
      @calls = []
      @dvd_rows = dvd_rows
      @fetch_answer = fetch_answer
    end

    def reusable? = true

    # Only the firmware of the machine that a caller builds is ever read here.
    def servers = self

    def new(id:, computer_name:, generation:)
      @firmware_of = [id, computer_name, generation]
      self
    end

    def firmware
      @calls << [:firmware, *@firmware_of]
      raise secure_boot if secure_boot.is_a?(Exception)

      Struct.new(:secure_boot).new(secure_boot)
    end

    def attach_vm_boot_dvd(vm_id:, path:, secure_boot_template: nil, computer_name: nil, **_rest)
      @calls << [:attach_vm_boot_dvd, vm_id, path, secure_boot_template, computer_name]
      []
    end

    def get_vm_dvd_drive(vm_id:, computer_name: nil, **_rest)
      @calls << [:get_vm_dvd_drive, vm_id, computer_name]
      @dvd_rows
    end

    def eject_vm_dvd_drive(id:, vm_id:, computer_name: nil, **_rest)
      @calls << [:eject_vm_dvd_drive, id, vm_id, computer_name]
      # fog answers the eject with the re-read drive row: the emptied drive.
      { id: id, vm_id: vm_id, path: '' }
    end

    def fetch_url_to_path(url:, path:, sha256:, size:, computer_name: nil, **_options)
      @calls << [:fetch_url_to_path, url, path, sha256, size, computer_name]
      @fetch_answer.nil? ? size : @fetch_answer
    end

    def remove_files(targets:, computer_name: nil, **_options)
      @calls << [:remove_files, targets, computer_name]
      targets.map { |target| { path: target[:path], removed: true, error: '' } }
    end

    def call_count(request)
      @calls.count { |(name, _)| name == request }
    end
  end

  # The SCVMM-mode machine: the ride reads it in the fog model's measured
  # shape (state, the owning node's name, the reported Location, the live
  # firmware type), and its start rides the control plane's power verb —
  # mirroring fog's model dispatch (service.scvmm? routes start to
  # start_scvmm_vm), which is the route the suite pins.
  class ScvmmBootdiskMachineDouble
    attr_reader :id, :state, :computer_name, :path, :generation, :starts, :scvmm_status

    def initialize(id, control:, state: :Off, computer_name: 'node-a1',
                   path: 'C:\\ClusterStorage\\Volume1\\web1', generation: :UEFI, secure_boot: false,
                   scvmm_status: nil)
      @id = id
      @control = control
      @state = state
      @computer_name = computer_name
      @path = path
      @generation = generation
      @secure_boot = secure_boot
      @scvmm_status = scvmm_status
      @starts = 0
    end

    def foreman_firmware_type
      return 'bios' if generation == :BIOS

      @secure_boot ? 'uefi_secure_boot' : 'uefi'
    end

    def start
      @control.start_scvmm_vm(id: id)
      @starts += 1
      self
    end

    def reload
      self
    end
  end
end
