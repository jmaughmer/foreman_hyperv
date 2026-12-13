# frozen_string_literal: true

module ForemanHyperv
  # The SCVMM management mode's settings: what the control plane dials with,
  # and what the resource refuses to be configured as. Writers normalize;
  # validators run at save and refuse the value verbatim, never repairing it —
  # the TransportSettings doctrine, one module over. The three fog options ride
  # the PRIMARY client only; client_for_node stays a direct-mode node client.
  module ScvmmSettings
    extend ActiveSupport::Concern

    # Learn's own number: "The default port used to connect to a VMM server is
    # TCP port 8100" — the VMM service port, not the WinRM listener's.
    SCVMM_DEFAULT_PORT = 8100
    SCVMM_PORT_RANGE = (1..65_535)
    # The async job wait's ceiling: how long the Dynflow wait polls a create
    # job before it fails the task (the wait suspends between reads — the
    # number never blocks an HTTP request). Whole seconds, independent of the
    # operation wait: the wait runs on its own worker, not inside any request.
    SCVMM_JOB_TIMEOUT_RANGE = (60..7200)
    SCVMM_JOB_TIMEOUT_DEFAULT = 1800

    included do
      validate :hyperv_scvmm_settings
    end

    # The management mode, stored as the downcased string the writer normalizes;
    # blank names the direct mode every existing client uses.
    def hyperv_management_mode
      attrs[:hyperv_management_mode]
    end

    def hyperv_management_mode=(value)
      attrs[:hyperv_management_mode] = value.to_s.strip.downcase.presence
    end

    # The VMM server the control plane names; blank falls to fog's localhost
    # default (the D1 posture: -ComputerName localhost on the VMM server itself).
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

    # The wait the job wait actually rides. A legacy stored value — the
    # pre-0.3.0 window era's seconds, every one below the new floor — reads as
    # the default: the old number never meant the async wait, and repairing it
    # silently would invent an operator intent the field never carried.
    def effective_scvmm_job_timeout
      value = hyperv_scvmm_job_timeout
      value.is_a?(Integer) && SCVMM_JOB_TIMEOUT_RANGE.cover?(value) ? value : SCVMM_JOB_TIMEOUT_DEFAULT
    end

    # True when the control plane rides SCVMM. A blank mode is the direct mode.
    def scvmm_management?
      hyperv_management_mode.to_s == 'scvmm'
    end

    # The three fog options, attached to the PRIMARY client only. Empty in
    # direct mode, so a direct client composes byte-identically and the data
    # plane never changes shape.
    def scvmm_fog_options
      return {} unless scvmm_management?

      {
        hyperv_management_mode: :scvmm,
        hyperv_scvmm_server: hyperv_scvmm_server.presence || 'localhost',
        hyperv_scvmm_port: hyperv_scvmm_port || SCVMM_DEFAULT_PORT
      }
    end

    private

    # The four keys' combined verdict; each refusal names the value verbatim.
    def hyperv_scvmm_settings
      # The mode choice validates in every mode; the SCVMM settings validate
      # only where the mode exists: a direct-mode resource hides (and the
      # toggle disables) the fieldset, so a stale value it never carries is
      # not this save's to refuse.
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

    # fog's HostInput is the one owner of the host shape; the predicate keeps
    # the plugin from duplicating its regex.
    def hyperv_scvmm_server_shape
      value = hyperv_scvmm_server
      return if value.blank? || Fog::Hyperv::Utils::HostInput.valid_host_input?(value)

      errors.add(:hyperv_scvmm_server,
                 format(_('%{value} is not one host name or address (letters, digits, dots, hyphens, ' \
                          'or a bracketed IPv6) — refused, not repaired'), value: value.inspect))
    end

    def hyperv_scvmm_port_shape
      value = hyperv_scvmm_port
      return if value.nil? || (value.is_a?(Integer) && SCVMM_PORT_RANGE.cover?(value))

      errors.add(:hyperv_scvmm_port,
                 format(_('%{value} is not a port between %{min} and %{max}'),
                        value: value, min: SCVMM_PORT_RANGE.min, max: SCVMM_PORT_RANGE.max))
    end

    # A set timeout owes the new range; a blank one stands aside for the
    # default. A legacy window-era value (< the floor) rides unrefused — it
    # reads as the default, and refusing it would force a re-save on a field
    # the operator never touched.
    def hyperv_scvmm_job_timeout_shape
      value = hyperv_scvmm_job_timeout
      return if value.nil?
      return if value.is_a?(Integer) && value < SCVMM_JOB_TIMEOUT_RANGE.min

      return if value.is_a?(Integer) && SCVMM_JOB_TIMEOUT_RANGE.cover?(value)

      errors.add(:hyperv_scvmm_job_timeout,
                 format(_('%{value} is not a job timeout in whole seconds between %{min} and %{max}'),
                        value: value, min: SCVMM_JOB_TIMEOUT_RANGE.min, max: SCVMM_JOB_TIMEOUT_RANGE.max))
    end
  end
end
