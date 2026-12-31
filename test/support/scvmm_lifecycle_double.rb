# frozen_string_literal: true

require_relative 'awakened_fog'

# The fog world the SCVMM lifecycle and NIC-gate suites share: every consumed
# request is scripted (an Exception answer raises, an Array answer queues) and
# recorded, so the wire budgets and the refusal-before-wire claims are
# counted, not inferred. A keyword the real request does not take fails the
# test, and so does a call the test did not script. The contract-drift gate is recording_client.rb's
# RecordingFogDouble + verify_fog_double!; this double scripts the answers
# those suites need on top of the same request names.
module TestSupport
  class ScvmmLifecycleServerDouble
    attr_reader :row, :id, :scvmm_id, :starts, :reloads
    attr_accessor :scvmm_job_id, :scvmm_status, :scvmm_planned_macs, :scvmm_written_adapters

    def initialize(row)
      @row = row
      @id = row[:id]
      @scvmm_id = row[:scvmm_id]
      @starts = 0
      @reloads = 0
    end

    # The fog row's comparison fields (the named-change diff reads them): the
    # row answers them exactly as the mapped row carries them — the machine's
    # settings fields included, so the settings gates diff a real row.
    %i[name notes memory_startup processor_count generation state
       dynamic_memory_enabled memory_minimum memory_maximum
       highly_available preferred_owners host_cluster_name path tpm_enabled].each do |field|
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

  class ScvmmLifecycleFogDouble
    REQUESTS = %i[
      new_scvmm_vm set_scvmm_vm remove_scvmm_vm start_scvmm_vm
      get_scvmm_vm get_scvmm_vm_display_summary get_scvmm_job get_scvmm_fabric
      edit_scvmm_vm_devices finish_scvmm_vm
    ].freeze

    # The finisher's default answer: a completed run with no adapters — the
    # post-create grants, MACs, and steps are fog's own contract now, and the
    # finisher tests pin the payload instead.
    FINISH_COMPLETED = { vm: {}, network_adapters: [], steps: [], completed: true }.freeze

    # The device edit's default answer: every step done.
    DEVICES_COMPLETED = { steps: [], network_adapters: [], completed: true }.freeze

    # The only requests a test may leave unscripted.
    DEFAULTS = {
      edit_scvmm_vm_devices: DEVICES_COMPLETED,
      finish_scvmm_vm: FINISH_COMPLETED,
      get_scvmm_fabric: {}.freeze
    }.freeze

    attr_reader :calls

    def initialize(answers = {})
      @answers = answers
      @calls = []
    end

    REQUESTS.each do |request|
      next if request == :get_scvmm_vm

      define_method(request) do |**kwargs|
        record(request, kwargs)
        answer = scripted(request)
        # An Array answer is a queue: one entry per call.
        answer = answer.shift if answer.is_a?(Array)
        raise answer if answer.is_a?(Exception)

        answer
      end
    end

    # The D3 lookup: a Hash of id=>row answers, a miss raises the sentinel.
    # The cached-SCVMM-ID hint rides the request (the plugin passes it);
    # the double answers by VMId either way.
    def get_scvmm_vm(**kwargs)
      record(:get_scvmm_vm, { id: nil, scvmm_id: nil }.merge(kwargs))
      rows = @answers[:get_scvmm_vm] || {}
      id = kwargs[:id]
      return rows unless id

      row = rows[id]
      raise Fog::Errors::NotFound, "no virtual machine matches #{id}" if row.nil?

      row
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

    private

    # Minitest::Assertion is not a StandardError, so no rescue in the code
    # under test can hide it.
    def scripted(request)
      @answers.fetch(request) do
        DEFAULTS.fetch(request) { raise Minitest::Assertion, "this test did not script an answer for #{request}" }
      end
    end

    def record(request, kwargs)
      real = AwakenedFog.real
      raise Minitest::Assertion, "fog has no request #{request}" unless real.public_method_defined?(request)

      takes = real.instance_method(request).parameters
      unknown = kwargs.keys - takes.map(&:last)
      missing = takes.filter_map { |kind, name| name if kind == :keyreq } - kwargs.keys
      unless unknown.empty? && missing.empty?
        raise Minitest::Assertion,
              "#{request} was called wrongly: unknown #{unknown.inspect}, missing #{missing.inspect}"
      end

      @calls << [request, kwargs]
    end
  end
end
