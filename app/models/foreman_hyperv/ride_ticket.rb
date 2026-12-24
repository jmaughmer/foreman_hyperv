# frozen_string_literal: true

module ForemanHyperv
  # The claimed transfer and the identities its cache keys can resolve to.
  class RideTicket
    attr_reader :key, :vm_id, :canonical_id, :claim_id, :task_id
    attr_accessor :power_requested

    # rubocop:disable-next Metrics/ParameterLists -- the ticket carries its observed generation
    def initialize(key:, vm_id:, canonical_id:, attributes:, claim_id: nil, task_id: nil)
      @key = key.to_s
      @vm_id = vm_id
      @canonical_id = canonical_id
      @claim_id = claim_id || canonical_id
      @task_id = task_id
      @attributes = (attributes || {}).with_indifferent_access
      @power_requested = nil
    end

    delegate :[], :to_h, to: :@attributes

    def merge!(attributes)
      @attributes.merge!(attributes.with_indifferent_access)
      self
    end

    def with_indifferent_access
      self
    end

    def present?
      true
    end

    def blank?
      false
    end
  end
end
