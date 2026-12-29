# frozen_string_literal: true

module ForemanHyperv
  # SCVMM mode settings. Checked on save, never repaired; sent to the main client only.
  module ScvmmSettings
    extend ActiveSupport::Concern

    # Learn's own number: "The default port used to connect to a VMM server is
    # TCP port 8100" — the VMM service port, not the WinRM listener's.
    SCVMM_DEFAULT_PORT = 8100
    SCVMM_PORT_RANGE = (1..65_535)
    # The async wait's ceiling in seconds; suspends between reads, never blocks a request.
    SCVMM_JOB_TIMEOUT_RANGE = (60..7200)
    SCVMM_JOB_TIMEOUT_DEFAULT = 1800

    included do
      validate :hyperv_scvmm_settings
    end

    # Blank mode names the direct mode every existing client uses.
    def hyperv_management_mode
      attrs[:hyperv_management_mode]
    end

    def hyperv_management_mode=(value)
      attrs[:hyperv_management_mode] = value.to_s.strip.downcase.presence
    end

    # Blank falls to fog's localhost default (-ComputerName localhost on the VMM server itself).
    def hyperv_scvmm_server
      attrs[:hyperv_scvmm_server]
    end

    def hyperv_scvmm_server=(value)
      attrs[:hyperv_scvmm_server] = value.to_s.strip.presence
    end

    def hyperv_scvmm_port
      attrs[:hyperv_scvmm_port]
    end

    def hyperv_scvmm_port=(value)
      attrs[:hyperv_scvmm_port] = whole_seconds(value)
    end

    def hyperv_scvmm_job_timeout
      attrs[:hyperv_scvmm_job_timeout]
    end

    def hyperv_scvmm_job_timeout=(value)
      attrs[:hyperv_scvmm_job_timeout] = whole_seconds(value)
    end

    # The wait in seconds. A value below the allowed range reads as the default.
    def effective_scvmm_job_timeout
      value = hyperv_scvmm_job_timeout
      value.is_a?(Integer) && SCVMM_JOB_TIMEOUT_RANGE.cover?(value) ? value : SCVMM_JOB_TIMEOUT_DEFAULT
    end

    # Whether SCVMM manages the machines. A blank mode is direct.
    def scvmm_management?
      hyperv_management_mode.to_s == 'scvmm'
    end

    # fog options on the primary client only; empty in direct mode.
    def scvmm_fog_options
      return {} unless scvmm_management?

      {
        hyperv_management_mode: :scvmm,
        hyperv_scvmm_server: hyperv_scvmm_server.presence || 'localhost',
        hyperv_scvmm_port: hyperv_scvmm_port || SCVMM_DEFAULT_PORT
      }
    end

    private

    # Each refusal names the value verbatim. Direct mode hides the fieldset, so stale values are not refused.
    def hyperv_scvmm_settings
      hyperv_management_mode_choice
      return unless scvmm_management?

      hyperv_scvmm_server_shape
      hyperv_scvmm_port_shape
      hyperv_scvmm_job_timeout_shape
    end

    def hyperv_management_mode_choice
      value = hyperv_management_mode
      return if value.nil? || %w[direct scvmm].include?(value)

      errors.add(:hyperv_management_mode,
                 format(_('%{mode} is not a management mode: direct or scvmm'), mode: value.inspect))
    end

    # fog's HostInput owns the host shape; the predicate avoids duplicating its regex.
    def hyperv_scvmm_server_shape
      value = hyperv_scvmm_server
      return if value.blank? || Fog::Hyperv::Utils::HostInput.valid_host_input?(value)

      errors.add(:hyperv_scvmm_server,
                 format(_('%{value} is not one host name or address (letters, digits, dots, hyphens, ' \
                          'underscores, or a bracketed IPv6) — refused, not repaired'), value: value.inspect))
    end

    def hyperv_scvmm_port_shape
      value = hyperv_scvmm_port
      return if value.nil? || (value.is_a?(Integer) && SCVMM_PORT_RANGE.cover?(value))

      errors.add(:hyperv_scvmm_port,
                 format(_('%{value} is not a port between %{min} and %{max}'),
                        value: value, min: SCVMM_PORT_RANGE.min, max: SCVMM_PORT_RANGE.max))
    end

    # Blank uses the default. A lower value that an older version stored is accepted while nobody
    # changes it, so that other settings can still be saved.
    def hyperv_scvmm_job_timeout_shape
      value = hyperv_scvmm_job_timeout
      return if value.nil? || (value.is_a?(Integer) && SCVMM_JOB_TIMEOUT_RANGE.cover?(value))
      return if value.is_a?(Integer) && value < SCVMM_JOB_TIMEOUT_RANGE.min && persisted? &&
                attrs_in_database.to_h[:hyperv_scvmm_job_timeout] == value

      errors.add(:hyperv_scvmm_job_timeout,
                 format(_('%{value} is not a job timeout in whole seconds between %{min} and %{max}'),
                        value: value, min: SCVMM_JOB_TIMEOUT_RANGE.min, max: SCVMM_JOB_TIMEOUT_RANGE.max))
    end
  end
end
