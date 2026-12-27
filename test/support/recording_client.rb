# frozen_string_literal: true

require_relative 'contract_helper'

# The recording fog-client double. ContractHelper said the
# ad-hoc Struct doubles were where the silent drift lived; this is the double
# that cannot drift quietly: it DEFINES its methods from
# ContractHelper::FOG_CLIENT_CONTRACT itself, so the double and the contract
# list are one edit, and verify_fog_double! pins both against the real
# Fog::Hyperv::Compute::Real.
#
# Recording units are fog REQUESTS — one request call is one shell on the
# wire, and run_wql is the separate WQL ledger WinRmBudgetHelper counts.
module TestSupport
  # A stand-in for a fog model collection: real callers ask .all (to read
  # attributes) or .load(attributes) (to rebuild models from cached ones),
  # and core iterates the result. .load answers the SCRIPTED models — one
  # double scripts one endpoint, so the rebuild of a list it just served is
  # that same list — and keeps the attributes it was handed, so a test can
  # assert the round-trip through the caller's cache block actually ran.
  class FogCollection
    include Enumerable

    attr_reader :loaded

    def initialize(models)
      @models = models
      @loaded = nil
    end

    def all(_filters = {})
      @models
    end

    def load(attributes)
      @loaded = attributes
      @models
    end

    def each(&block)
      @models.each(&block)
    end
  end

  # cache.cache(key) { block } passthrough for unsaved test resources, where
  # core's ComputeResourceCache would skip (or wrongly keep) a write.
  class PassthroughCache
    def cache(_key)
      yield
    end
  end

  class RecordingFogDouble
    attr_reader :recorded_shells, :recorded_wql, :close_count

    # answers: { clusters: <collection-or-models>, supports_clusters?: true,
    #            run_cmd: <parsed answer>, ... } — anything unset answers an
    # empty FogCollection so a test only scripts what it asserts.
    def initialize(answers = {})
      @answers = answers
      @recorded_shells = []
      @recorded_wql = []
      @close_count = 0
    end

    # Stands in for the fog client's connection teardown so registry tests can
    # count closes against a double.
    def close
      @close_count += 1
      nil
    end

    ContractHelper::FOG_CLIENT_CONTRACT.each do |request|
      next if %i[run_cmd run_wql supports_clusters? reusable?].include?(request)

      define_method(request) do |*args, **options|
        @recorded_shells << [request, args, options]
        answer_for(request)
      end
    end

    # The pool's reuse gate is a capability probe, not a request: it opens no
    # shell, so it rides no recording — the answers hash scripts it like any
    # other answer, and an unscripted client is reusable (a warm shell).
    def reusable?
      @answers.key?(:reusable?) ? @answers[:reusable?] : true
    end

    def run_cmd(cmd, **options)
      @recorded_shells << [:run_cmd, cmd, options]
      @answers.key?(:run_cmd) ? @answers[:run_cmd] : []
    end

    def run_wql(query, **options)
      @recorded_wql << [query, options]
      @answers.key?(:run_wql) ? @answers[:run_wql] : {}
    end

    def supports_clusters?
      # The probe is a WQL read on the wire — fog runs it as
      # run_wql('SELECT Name FROM MSCluster_ResourceGroup', root/mscluster) —
      # not a shell, so it rides the WQL ledger the budget helper counts.
      @recorded_wql << [:supports_clusters?, {}]
      @answers.key?(:supports_clusters?) ? @answers[:supports_clusters?] : true
    end

    private

    def answer_for(request)
      return @answers[request] if @answers.key?(request)

      FogCollection.new([])
    end
  end
end
