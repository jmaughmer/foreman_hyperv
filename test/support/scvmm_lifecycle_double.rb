# frozen_string_literal: true

# The fog world the SCVMM lifecycle and NIC-gate suites share: every consumed
# request is scripted (an Exception answer raises, an Array answer queues) and
# recorded, so the wire budgets and the refusal-before-wire claims are
# counted, not inferred. The contract-drift gate is recording_client.rb's
# RecordingFogDouble + verify_fog_double!; this double scripts the answers
# those suites need on top of the same request names.
module TestSupport
  class ScvmmLifecycleServerDouble
    attr_reader :row, :id, :scvmm_id, :starts, :reloads, :hard_drives
    attr_accessor :scvmm_job_id, :scvmm_status, :scvmm_planned_macs

    def initialize(row, hard_drives: nil)
      @row = row
      @id = row[:id]
      @scvmm_id = row[:scvmm_id]
      # The scripted row may carry the machine's drives (the double answers
      # the child collection the resize comparison reads); an explicit list
      # wins over the row's.
      @hard_drives = hard_drives || row[:hard_drives] || []
      @starts = 0
      @reloads = 0
    end

    # The fog row's comparison fields (the named-change diff reads them): the
    # row answers them exactly as the mapped row carries them — the machine's
    # settings fields included, so the settings gates diff a real row.
    %i[name notes memory_startup processor_count generation state
       dynamic_memory_enabled memory_minimum memory_maximum
       highly_available preferred_owners host_cluster_name path].each do |field|
      define_method(field) { row[field] }
    end

    # The save's merge: the edit's own answer updates the row the comparison
    # fields read — the reload it replaced.
    def merge_attributes(reply)
      @row = @row.merge(reply || {})
      self
    end

    def start
      @starts += 1
      self
    end

    def reload
      @reloads += 1
      self
    end
  end

  class ScvmmLifecycleDriveDouble
    attr_reader :id, :size

    def initialize(id, size:)
      @id = id
      @size = size
    end
  end

  class ScvmmLifecycleFogDouble
    REQUESTS = %i[
      new_scvmm_vm set_scvmm_vm remove_scvmm_vm start_scvmm_vm
      get_scvmm_vm get_scvmm_vm_display_summary get_scvmm_job get_scvmm_fabric
      add_scvmm_vm_network_adapter set_scvmm_vm_network_adapter remove_scvmm_vm_network_adapter
      grant_scvmm_mac_address grant_scvmm_ip_address revoke_scvmm_ip_address
      add_scvmm_vm_hard_disk_drive remove_scvmm_vm_hard_disk_drive expand_scvmm_vm_hard_disk_drive
      finish_scvmm_vm
    ].freeze

    # The finisher's default answer: a completed run with no adapters — the
    # post-create grants, MACs, and steps are fog's own contract now, and the
    # finisher tests pin the payload instead.
    FINISH_COMPLETED = { vm: {}, network_adapters: [], steps: [], completed: true }.freeze

    attr_reader :calls

    def initialize(answers = {})
      @answers = answers
      @calls = []
    end

    REQUESTS.each do |request|
      next if %i[get_scvmm_vm get_scvmm_job finish_scvmm_vm].include?(request)

      define_method(request) do |**kwargs|
        @calls << [request, kwargs]
        answer = @answers.fetch(request, {})
        raise answer if answer.is_a?(Exception)

        answer
      end
    end

    # The finisher's ONE call: the answer defaults to a completed run (the
    # constant above); the finish-specific tests answer their own shape.
    def finish_scvmm_vm(**kwargs)
      @calls << [:finish_scvmm_vm, kwargs]
      answer = @answers.fetch(:finish_scvmm_vm, FINISH_COMPLETED)
      raise answer if answer.is_a?(Exception)

      answer
    end

    # The D3 lookup: a Hash of id=>row answers, a miss raises the sentinel.
    # The cached-SCVMM-ID hint rides the request (the plugin passes it);
    # the double answers by VMId either way.
    def get_scvmm_vm(id: nil, scvmm_id: nil)
      @calls << [:get_scvmm_vm, { id: id, scvmm_id: scvmm_id }]
      rows = @answers[:get_scvmm_vm] || {}
      return rows unless id

      row = rows[id]
      raise Fog::Errors::NotFound, "no virtual machine matches #{id}" if row.nil?

      row
    end

    # The job read: an Array answer queues (the poll's failed-read leg), a
    # single answer repeats.
    def get_scvmm_job(id:)
      @calls << [:get_scvmm_job, { id: id }]
      answer = @answers[:get_scvmm_job]
      answer = answer.shift if answer.is_a?(Array)
      raise answer if answer.is_a?(Exception)

      answer
    end

    # The fog collection's .new answers the scripted server models: the class
    # itself is what the lifecycle's `client.servers.new(row)` builds from.
    def servers
      ScvmmLifecycleServerDouble
    end

    def call_count(request)
      @calls.count { |(name, _)| name == request }
    end

    def last_kwargs(request)
      @calls.reverse_each.find { |(name, _)| name == request }&.last
    end

    def kwargs_for(request)
      @calls.filter_map { |(name, kwargs)| kwargs if name == request }
    end
  end
end
