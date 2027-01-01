# frozen_string_literal: true

module ForemanHyperv
  # What the resource dials with, and what it refuses to be configured as.
  # Writers normalize; validators run at save and refuse the value verbatim, never repairing it.
  module TransportSettings
    # The WinRM waits every client this resource composes insists on; the receive
    # wait stays above the operation wait so a receive never kills an operation.
    WINRM_OPERATION_TIMEOUT = 90
    WINRM_RECEIVE_TIMEOUT = 120

    # One `NODE = host[:port]` override line: bare host names, never a scheme, path or whitespace.
    # A name is one DNS label; the override host is a dotted name OR a bracketed IPv6 literal.
    NODE_OVERRIDE_LABEL = /[A-Za-z0-9](?:[A-Za-z0-9_-]*[A-Za-z0-9])?/
    NODE_OVERRIDE_HOST = /\A(?:#{NODE_OVERRIDE_LABEL}(?:\.#{NODE_OVERRIDE_LABEL})*|\[[0-9A-Fa-f:]+\])\z/
    NODE_OVERRIDE_PORT = /\A[1-9][0-9]{0,4}\z/
    # The CA file (and a certificate transport's pair) read on the Foreman host: an absolute POSIX path.
    CA_TRUST_PATH_SHAPE = %r{\A/[A-Za-z0-9._\-/]+\z}
    SENSITIVE_PATH_PREFIXES = %w[
      /proc/ /sys/ /dev/ /etc/shadow /etc/gshadow /etc/foreman/encryption_key
    ].freeze

    # The auth transports an endpoint may be pinned to; blank lets fog choose — fog's own names.
    TRANSPORT_CHOICES = ['', 'negotiate', 'kerberos', 'ssl'].freeze

    # A realm and a Kerberos service class: plain name characters only.
    REALM_SHAPE = /\A[A-Za-z0-9][A-Za-z0-9.-]*\z/

    # Whole seconds on one request leg; the receive leg must strictly outlive the operation leg.
    WIRE_WAIT_RANGE = (1..3600)

    CACHE_TTL_RANGE = (10..86_400)

    # Verifying the https peer certificate is fog's default and stays the plugin's.
    def hyperv_ssl_verify
      value = attrs[:hyperv_ssl_verify]
      return true if value.nil?

      value
    end

    def hyperv_ssl_verify=(value)
      attrs[:hyperv_ssl_verify] = ActiveModel::Type::Boolean.new.cast(value)
    end

    def hyperv_ca_trust_path
      attrs[:hyperv_ca_trust_path]
    end

    def hyperv_ca_trust_path=(value)
      attrs[:hyperv_ca_trust_path] = value.to_s.strip.presence
    end

    # The operator's node→endpoint override map, kept exactly as written.
    def hyperv_node_overrides
      attrs[:hyperv_node_overrides]
    end

    def hyperv_node_overrides=(value)
      attrs[:hyperv_node_overrides] = value.to_s.presence
    end

    def hyperv_transport
      attrs[:hyperv_transport]
    end

    def hyperv_transport=(value)
      attrs[:hyperv_transport] = value.to_s.strip.downcase.presence
    end

    def hyperv_realm
      attrs[:hyperv_realm]
    end

    def hyperv_realm=(value)
      attrs[:hyperv_realm] = value.to_s.strip.presence
    end

    def hyperv_service
      attrs[:hyperv_service]
    end

    def hyperv_service=(value)
      attrs[:hyperv_service] = value.to_s.strip.presence
    end

    def hyperv_client_cert
      attrs[:hyperv_client_cert]
    end

    def hyperv_client_cert=(value)
      attrs[:hyperv_client_cert] = value.to_s.strip.presence
    end

    def hyperv_client_key
      attrs[:hyperv_client_key]
    end

    def hyperv_client_key=(value)
      attrs[:hyperv_client_key] = value.to_s.strip.presence
    end

    def hyperv_key_pass
      stored = attrs[:hyperv_key_pass]
      return nil if stored.blank?

      plain = decrypt_field(stored.to_s)
      return plain unless matches_prefix?(plain)

      # Foreman answers the encrypted text itself when the encryption key does not fit.
      logger&.warn("Hyperv #{name}: stored client key passphrase could not be decrypted, check ENCRYPTION_KEY")
      nil
    rescue StandardError => e
      logger&.warn("Hyperv #{name}: stored client key passphrase could not be decrypted (#{e.class})")
      nil
    end

    # A blank submission never wipes a stored passphrase: the edit form renders
    # the field empty and submits it on every save. A legacy plaintext value is
    # re-encrypted on this write when a key is present, so the upgrade migrates
    # it on the next save without the operator touching the field.
    def hyperv_key_pass=(value)
      text = value.to_s
      @hyperv_key_pass_submitted = text.strip.present?
      if text.strip.empty?
        stored = attrs[:hyperv_key_pass]
        attrs[:hyperv_key_pass] = encrypt_field(stored) if stored.present? && !matches_prefix?(stored)
        return
      end

      attrs[:hyperv_key_pass] = encrypt_field(text)
    end

    # The clear control is submission-only: it is never rendered checked (the
    # stored passphrase is not echoed), and the before_validation hook consumes
    # it — after every assignment, so the verdict never depends on the order
    # the form's attributes arrived in.
    def hyperv_clear_key_pass
      @hyperv_clear_key_pass == true
    end

    def hyperv_clear_key_pass=(value)
      @hyperv_clear_key_pass = ActiveModel::Type::Boolean.new.cast(value)
    end

    def hyperv_operation_timeout
      attrs[:hyperv_operation_timeout]
    end

    def hyperv_operation_timeout=(value)
      attrs[:hyperv_operation_timeout] = whole_seconds(value)
    end

    def hyperv_receive_timeout
      attrs[:hyperv_receive_timeout]
    end

    def hyperv_receive_timeout=(value)
      attrs[:hyperv_receive_timeout] = whole_seconds(value)
    end

    def hyperv_cache_ttl_seconds
      attrs[:hyperv_cache_ttl_seconds]
    end

    def hyperv_cache_ttl_seconds=(value)
      attrs[:hyperv_cache_ttl_seconds] = whole_seconds(value)
    end

    # fog chooses Kerberos by itself when only a realm is given.
    def kerberos_transport?
      hyperv_transport == 'kerberos' || (hyperv_transport.blank? && hyperv_realm.present?)
    end

    # Composition only: building the client never dials for the endpoint's self-reported names.
    # With hyperv_keep_session on, the client is checked out of (and checked
    # back into, at request end) the warm-session pool under the connection's
    # own key; the pool is inert while the setting is off.
    def client
      @client ||= begin
        key = session_pool_key
        pooled = ForemanHyperv::ClientPool.checkout(key) do
          Fog::Compute.new(fog_client_options(url, primary: true))
        end
        ForemanHyperv::ClientRegistry.track(pooled, pool_key: key)
      end
    end

    # The pool key: the resource's id and the connection fingerprint — an
    # edit to the connection changes the fingerprint, so the pool never hands
    # one endpoint's warm client to another's request. A node client appends
    # its own endpoint URL.
    def session_pool_key(node_url = nil)
      key = "#{id}:#{connection_fingerprint}"
      node_url.present? ? "#{key}:#{node_url}" : key
    end

    # The options of every fog client. Only the main client (`primary: true`) gets the SCVMM
    # options; the client of a node always talks to Hyper-V directly.
    def fog_client_options(endpoint, primary: false)
      options = {
        provider: :HyperV,
        hyperv_endpoint: endpoint,
        hyperv_username: user,
        hyperv_password: password
      }
      options[:hyperv_ca_trust_path] = hyperv_ca_trust_path if hyperv_ca_trust_path.present?
      options[:hyperv_ssl_verify] = false if hyperv_ssl_verify == false
      options[:hyperv_transport] = hyperv_transport if hyperv_transport.present?
      options[:hyperv_realm] = hyperv_realm if hyperv_realm.present?
      options[:hyperv_service] = hyperv_service if hyperv_service.present?
      options[:hyperv_client_cert] = hyperv_client_cert if hyperv_client_cert.present?
      options[:hyperv_client_key] = hyperv_client_key if hyperv_client_key.present?
      options[:hyperv_key_pass] = hyperv_key_pass if hyperv_key_pass.present?
      options[:hyperv_operation_timeout] = hyperv_operation_timeout || WINRM_OPERATION_TIMEOUT
      options[:hyperv_receive_timeout] = hyperv_receive_timeout || WINRM_RECEIVE_TIMEOUT
      options.merge!(scvmm_fog_options) if primary
      options
    end

    private

    # Whole seconds. Anything else stays as it was typed, so that the validation names it.
    def whole_seconds(value)
      text = value.to_s.strip
      return nil if text.empty?

      Integer(text, 10)
    rescue ArgumentError
      text
    end

    # One shape test and one wording for every absolute-path field, so the CA
    # file and a certificate transport's pair cannot drift apart.
    def refuse_unless_absolute_path(field, value)
      sensitive = SENSITIVE_PATH_PREFIXES.any? { |prefix| value.downcase.start_with?(prefix) }
      return if !sensitive && CA_TRUST_PATH_SHAPE.match?(value) && value.split('/').exclude?('..')

      errors.add(field,
                 format(_('%{value} is not a plain absolute path (no spaces, no backticks, no ' \
                          'subshell characters, no .. segments) — refused, not repaired'), value: value.inspect))
    end

    # Clearing the stored passphrase and entering a new one in the same save
    # contradict: the save refuses instead of guessing which the operator
    # meant. The writers record what THIS save submitted; this hook runs after
    # every assignment, so the verdict never depends on assignment order.
    def reconcile_key_pass_clear
      return unless hyperv_clear_key_pass

      if @hyperv_key_pass_submitted
        errors.add(:hyperv_key_pass,
                   _('clearing the stored passphrase and entering a new one are refused in the same save: ' \
                     'clear it in one save, set it in the next'))
        return
      end

      attrs.delete(:hyperv_key_pass)
    end

    def hyperv_node_overrides_shape
      validate_node_map_shape(:hyperv_node_overrides)
    end

    # Every non-blank line must read NODE = host[:port]; the error names the node verbatim.
    # The host is the one parser's answer: a bracketed IPv6 literal keeps its
    # brackets and its colons are address, never separator.
    def validate_node_map_shape(attr_name)
      public_send(attr_name).to_s.each_line do |line|
        next if line.strip.empty?

        node, value = line.split('=', 2)
        if node.nil? || value.nil? || node.strip.empty? || value.strip.empty?
          errors.add(attr_name, format(_('line %{line} is not NODE = host[:port]'), line: line.inspect))
          next
        end

        host, port = Fog::Hyperv::Utils::HostInput.split_host_port(value)
        next if NODE_OVERRIDE_HOST.match?(node.strip) &&
                NODE_OVERRIDE_HOST.match?(host) &&
                (port.nil? || (NODE_OVERRIDE_PORT.match?(port) && port.to_i <= 65_535))

        errors.add(attr_name,
                   format(_('for node %{node}: %{value} is not a bare host, host:port, or bracketed ' \
                            'IPv6 host:port (no scheme, no path, port 1-65535) — refused, not repaired'),
                          node: node.strip, value: value.strip.inspect))
      end
    end

    def hyperv_ca_trust_path_shape
      value = hyperv_ca_trust_path
      return if value.blank?

      refuse_unless_absolute_path(:hyperv_ca_trust_path, value)
    end

    def hyperv_transport_choice
      return if TRANSPORT_CHOICES.include?(hyperv_transport.to_s)

      errors.add(:hyperv_transport,
                 format(_('%{transport} is not one of: negotiate, kerberos, ssl ' \
                          '(blank means the transport is chosen from what else is configured)'),
                        transport: hyperv_transport.inspect))
    end

    def hyperv_transport_identities
      [[hyperv_realm, :hyperv_realm], [hyperv_service, :hyperv_service]].each do |value, field|
        next if value.nil? || REALM_SHAPE.match?(value)

        errors.add(field, format(_('%{value} carries characters a realm or service class ' \
                                   'does not carry (letters, digits, dots and hyphens only)'), value: value.inspect))
      end

      [[hyperv_client_cert, :hyperv_client_cert], [hyperv_client_key, :hyperv_client_key]].each do |value, field|
        next if value.nil?

        refuse_unless_absolute_path(field, value)
      end
      return if hyperv_client_cert.nil? || !url.to_s.downcase.start_with?('http://')

      errors.add(:hyperv_client_cert, _('needs an https URL: over http the client certificate is not sent'))
    end

    # Waits are seconds in range; absent sides stand in with their defaults for the comparison.
    def hyperv_wire_waits
      [[hyperv_operation_timeout, :hyperv_operation_timeout],
       [hyperv_receive_timeout, :hyperv_receive_timeout]].each do |value, field|
        next if value.nil? || (value.is_a?(Integer) && WIRE_WAIT_RANGE.cover?(value))

        errors.add(field, format(_('%{value} is not a wait in seconds between %{min} and %{max}'),
                                 value: value, min: WIRE_WAIT_RANGE.min, max: WIRE_WAIT_RANGE.max))
      end
      return if errors[:hyperv_operation_timeout].any? || errors[:hyperv_receive_timeout].any?

      operation = hyperv_operation_timeout || WINRM_OPERATION_TIMEOUT
      receive = hyperv_receive_timeout || WINRM_RECEIVE_TIMEOUT
      return if receive > operation

      errors.add(:hyperv_receive_timeout,
                 format(_('%{receive} does not exceed the operation wait %{operation} — a receive that ' \
                          'ties or loses its operation cuts commands off mid-flight'),
                        receive: receive, operation: operation))
    end

    def hyperv_cache_ttl
      value = hyperv_cache_ttl_seconds
      return if value.nil? || (value.is_a?(Integer) && CACHE_TTL_RANGE.cover?(value))

      errors.add(:hyperv_cache_ttl_seconds,
                 format(_('%{value} is not a lifetime in seconds between %{min} and %{max}'),
                        value: value, min: CACHE_TTL_RANGE.min, max: CACHE_TTL_RANGE.max))
    end
  end
end
