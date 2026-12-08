# frozen_string_literal: true

# The fog world the SCVMM lifecycle and NIC-gate suites share: every consumed
# request is scripted (an Exception answer raises, an Array answer queues) and
# recorded, so the wire budgets and the refusal-before-wire claims are
# counted, not inferred. The contract-drift gate is recording_client.rb's
# RecordingFogDouble + verify_fog_double!; this double scripts the answers
# those suites need on top of the same request names.
module TestSupport
  class ScvmmLifecycleServerDouble
    attr_reader :row, :id, :scvmm_id, :starts, :reloads
    attr_accessor :scvmm_job_id, :scvmm_status

    def initialize(row)
      @row = row
      @id = row[:id]
      @scvmm_id = row[:scvmm_id]
      @starts = 0
      @reloads = 0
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

  class ScvmmLifecycleFogDouble
    REQUESTS = %i[
      new_scvmm_vm set_scvmm_vm remove_scvmm_vm start_scvmm_vm
      get_scvmm_vm get_scvmm_vm_display_summary get_scvmm_job
      add_scvmm_vm_network_adapter set_scvmm_vm_network_adapter remove_scvmm_vm_network_adapter
      grant_scvmm_mac_address grant_scvmm_ip_address revoke_scvmm_ip_address
      add_scvmm_vm_hard_disk_drive remove_scvmm_vm_hard_disk_drive
    ].freeze

    attr_reader :calls

    def initialize(answers = {})
      @answers = answers
      @calls = []
    end

    REQUESTS.each do |request|
      next if %i[get_scvmm_vm get_scvmm_job].include?(request)

      define_method(request) do |**kwargs|
        @calls << [request, kwargs]
        answer = @answers.fetch(request, {})
        raise answer if answer.is_a?(Exception)

        answer
      end
    end

    # The D3 lookup: a Hash of id=>row answers, a miss raises the sentinel.
    def get_scvmm_vm(id: nil)
      @calls << [:get_scvmm_vm, { id: id }]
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
