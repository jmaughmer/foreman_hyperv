# frozen_string_literal: true

require 'digest'

module ForemanHyperv
  # Boot-disk claims in Rails.cache, which has no compare-and-swap. Every claim
  # writes only records keyed by its own token, plus one per-machine pointer
  # that a newer claim overwrites, so no step can undo another claim's write.
  class BootdiskClaimStore
    BOOTDISK_TICKET_PREFIX = 'foreman_hyperv/bootdisk_pull/'
    BOOTDISK_POWER_PREFIX = 'foreman_hyperv/bootdisk_power/'
    BOOTDISK_TASK_PREFIX = 'foreman_hyperv/bootdisk_task/'
    BOOTDISK_ATTACH_PREFIX = 'foreman_hyperv/bootdisk_attach/'
    BOOTDISK_FILE_PREFIX = 'foreman_hyperv/bootdisk_file/'
    BOOTDISK_ALIAS_PREFIX = 'foreman_hyperv/bootdisk_alias/'
    BOOTDISK_TICKET_TTL = 4.hours
    BOOTDISK_ATTACH_TTL = 7.days

    Claim = Struct.new(:canonical_id, :claim_id, :vm_id, :token, :key, :task_key, :power_key,
                       :attributes, keyword_init: true) do
      def task_id
        return @task_id if defined?(@task_id)

        @task_id = Rails.cache.read(task_key)
      end

      attr_writer :task_id
    end

    def initialize(compute_resource)
      @compute_resource = compute_resource
    end

    # The ticket goes first: the pointer must never name a claim without one.
    def create(canonical, attributes, token)
      token_id = digest(token)
      state = build_state(canonical, canonical, attributes.merge(claim_token: token), token_id)
      ttl = BOOTDISK_TICKET_TTL
      return unless Rails.cache.write(state.key, state.attributes, expires_in: ttl)
      return state if Rails.cache.write(current_key(canonical), token_id, expires_in: ttl)

      # A write that failed late may still have landed; it must name nothing.
      Rails.cache.delete(state.key)
      nil
    end

    # The canonical identity answers first; a claim made under the raw id before
    # its alias was written answers only while the canonical one holds none.
    def current(canonical, vm_id)
      claim_under(canonical, canonical) ||
        (claim_under(vm_id, canonical) unless same_identity?(vm_id, canonical))
    end

    def for_key(key, token)
      claim_id = extract_claim_id(key.to_s)
      claim_with(claim_id, canonical_id(claim_id), digest(token)) if claim_id.present? && token.present?
    end

    def current_matches?(state)
      current(state.canonical_id, state.vm_id)&.key == state.key
    rescue StandardError
      false
    end

    def remember_task(state, task_id)
      return false unless Rails.cache.write(state.task_key, task_id, expires_in: BOOTDISK_TICKET_TTL)

      state.task_id = task_id
      true
    end

    # Marks first, then checks: see #retire for the other half.
    def defer_power(state)
      return :unsafe unless Rails.cache.write(state.power_key, true, expires_in: BOOTDISK_TICKET_TTL)

      current_matches?(state) || :unsafe
    end

    # Answers the deferred power mark. The ticket goes before the mark is read, so
    # a mark is either read here or its writer finds the claim gone.
    def retire(state)
      superseded = superseded_by(state)
      Rails.cache.delete(state.key)
      power = Rails.cache.read(state.power_key)
      delete_records(state)
      delete_records(superseded) if superseded
      power
    end

    def scope = @compute_resource.id.to_s
    def ticket_key(identity) = "#{BOOTDISK_TICKET_PREFIX}#{scope}/#{identity.to_s.downcase}"
    def task_key(identity) = "#{BOOTDISK_TASK_PREFIX}#{scope}/#{identity.to_s.downcase}"
    def power_key(identity) = "#{BOOTDISK_POWER_PREFIX}#{scope}/#{identity.to_s.downcase}"
    def attach_key(identity) = "#{BOOTDISK_ATTACH_PREFIX}#{scope}/#{identity.to_s.downcase}"
    def file_key(identity) = "#{BOOTDISK_FILE_PREFIX}#{scope}/#{identity.to_s.downcase}"
    def alias_key(identity) = "#{BOOTDISK_ALIAS_PREFIX}#{scope}/#{identity.to_s.downcase}"
    def current_key(canonical) = "#{ticket_key(canonical)}/current"
    def token_ticket_key(canonical, token_id) = "#{ticket_key(canonical)}/claim/#{token_id}"
    def token_task_key(canonical, token_id) = "#{task_key(canonical)}/claim/#{token_id}"
    def token_power_key(canonical, token_id) = "#{power_key(canonical)}/claim/#{token_id}"

    def canonical_id(vm_id)
      Rails.cache.read(alias_key(vm_id)).presence || vm_id
    rescue StandardError
      vm_id
    end

    def write_alias(vm_id, scvmm_id)
      Rails.cache.write(alias_key(vm_id), scvmm_id.to_s.downcase, expires_in: BOOTDISK_TICKET_TTL)
    rescue StandardError => e
      log_warn("the boot disk identity alias for #{vm_id} could not be written (#{e.message})")
    end

    def record_attach_path(vm_id, path)
      Rails.cache.write(attach_key(vm_id), path, expires_in: BOOTDISK_ATTACH_TTL)
    rescue StandardError => e
      log_warn("the boot disk attach path could not be recorded for #{vm_id} (#{e.message})")
    end

    def read_attach_path(vm_id)
      Rails.cache.read(attach_key(vm_id))
    rescue StandardError
      nil
    end

    # The ISO on the node, known from before the copy until a sweep removed it. It is recorded
    # under every id of the machine, and forgetting it under one id forgets them all.
    def record_file(vm_ids, path:, node:)
      ids = Array(vm_ids).map(&:to_s).uniq
      ids.each do |vm_id|
        Rails.cache.write(file_key(vm_id), { 'path' => path, 'node' => node, 'ids' => ids },
                          expires_in: BOOTDISK_ATTACH_TTL)
      end
    rescue StandardError => e
      log_warn("the boot disk file could not be recorded for #{ids.join(', ')} (#{e.message})")
    end

    def read_file(vm_id)
      file = Rails.cache.read(file_key(vm_id))
      file.with_indifferent_access if file.is_a?(Hash) && file['path'].present?
    rescue StandardError
      nil
    end

    def forget_file(vm_id)
      ids = Array(read_file(vm_id)&.dig(:ids)) | [vm_id.to_s]
      ids.each { |id| Rails.cache.delete(file_key(id)) }
    rescue StandardError
      nil
    end

    private

    def digest(token) = Digest::SHA256.hexdigest(token.to_s)

    def claim_under(identity, canonical)
      token_id = Rails.cache.read(current_key(identity))
      claim_with(identity, canonical, token_id) if token_id.present?
    end

    def claim_with(claim_id, canonical, token_id)
      ticket = Rails.cache.read(token_ticket_key(claim_id, token_id))
      build_state(canonical, claim_id, ticket, token_id) if ticket.is_a?(Hash)
    end

    def build_state(canonical, claim_id, ticket, token_id)
      attributes = ticket.with_indifferent_access
      Claim.new(canonical_id: canonical, claim_id: claim_id, vm_id: attributes[:vm_id] || claim_id,
                token: attributes[:claim_token], key: token_ticket_key(claim_id, token_id),
                task_key: token_task_key(claim_id, token_id), power_key: token_power_key(claim_id, token_id),
                attributes: attributes)
    end

    # The raw-id claim a current canonical claim replaced. It leaves with its
    # replacement, or the raw-id fallback would bring it back.
    def superseded_by(state)
      return if same_identity?(state.vm_id, state.claim_id) || !same_identity?(state.claim_id, state.canonical_id)

      claim_under(state.vm_id, state.canonical_id) if current_matches?(state)
    end

    def delete_records(state)
      [state.key, state.task_key, state.power_key].each { |key| Rails.cache.delete(key) }
    end

    def same_identity?(one, other) = one.to_s.casecmp?(other.to_s)

    def extract_claim_id(key)
      prefix = ticket_key('')
      key.delete_prefix(prefix) if key.start_with?(prefix)
    end

    def log_warn(message)
      safe = ForemanHyperv::Text.sanitize(message.to_s.lines.first.to_s)
      @compute_resource.send(:logger).warn "Hyperv #{@compute_resource.name}: #{safe}"
    end
  end
end
