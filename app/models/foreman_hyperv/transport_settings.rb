# frozen_string_literal: true

module ForemanHyperv
  # What the resource dials with, and what it refuses to be configured as.
  #
  # Provider settings live in core's serialized attrs hash: adding one is a
  # reader, a writer and a line in the engine's parameter filter, never a schema
  # change. Writers normalize (blank stores as absent, text arrives stripped,
  # checkboxes arrive as real booleans) so every reader below answers one shape.
  #
  # The validators run at save, not at dial time, because a transport setting
  # that reaches the wire wrong fails as a timeout or an auth error somewhere far
  # from the field that caused it. Each refusal names the value verbatim and
  # refuses rather than repairing it: a realm with a stray character, a wait that
  # ties its own receive deadline, or an override line that is not
  # NODE = host[:port] is a mistake to fix, not a typo to guess at.
  #
  # Included into ForemanHyperv::Hyperv: the accessors and the client
  # composition are public (the views, the API and the fog client ask them);
  # the shape validators stay private.
  module TransportSettings

    # The WinRM waits every client this resource composes insists on
    # (measured): fog sends operation_timeout/receive_timeout ONLY when
    # configured, and nothing had ever configured them — the gem's own
    # measured 60 s/70 s then capped the path under the >=90 s this plugin sets
    # over the NTLM/fresh-connection worst case, and a stalled cold cluster
    # read ran against whatever the gem guesses. The receive wait stays above
    # the operation wait so a receive never kills an operation still inside
    # its own cap; at the cap the answer comes back partial (measured)
    # and the reads' own validation refuses it rather than trusting it.
    WINRM_OPERATION_TIMEOUT = 90
    WINRM_RECEIVE_TIMEOUT = 120

    # The shape of one `NODE = host[:port]` line of the operator's
    # node→endpoint override. Both sides are bare host names — never a
    # scheme, never a path, never whitespace. A value outside the shape is
    # REFUSED at save, not sanitized: the whole point of the override is that
    # exactly one string becomes the endpoint, and a silently repaired value
    # hides which string that was. (Backticks refused, not stripped — the
    # discipline.)
    NODE_OVERRIDE_HOST = /\A[A-Za-z0-9](?:[A-Za-z0-9-]*[A-Za-z0-9])?(?:\.[A-Za-z0-9](?:[A-Za-z0-9-]*[A-Za-z0-9])?)*\z/
    NODE_OVERRIDE_PORT = /\A[1-9][0-9]{0,4}\z/
    # The CA file the hardened per-node composition verifies against,
    # read on the FOREMAN host (fog builds the trust store there), so it is an
    # absolute POSIX path and nothing shell- or normalization-flavoured.
    # Refused at save, not repaired. The same rule answers for the client
    # certificate and key of a certificate transport.
    CA_TRUST_PATH_SHAPE = %r{\A/[A-Za-z0-9._\-/]+\z}

    # The auth transports an endpoint may be pinned to; blank means let fog
    # choose (a realm makes it Kerberos, a client certificate makes it the
    # certificate transport, Negotiate otherwise). These are fog's own names.
    TRANSPORT_CHOICES = ['', 'negotiate', 'kerberos', 'ssl'].freeze

    # A realm and a Kerberos service class are named into arguments the host
    # builds for kinit and the Negotiate handshake: plain name characters
    # only, refused at save rather than handed to the wire to interpret.
    REALM_SHAPE = /\A[A-Za-z0-9][A-Za-z0-9.-]*\z/

    # The WinRM wire waits are whole seconds on one request leg, and the
    # receive leg must strictly outlive the operation leg or the gem cuts a
    # command off mid-flight (the same rule fog enforces on the client).
    WIRE_WAIT_RANGE = (1..3600)

    # One endpoint's listings live no shorter than a page-refresh rhythm and
    # no longer than a day.
    CACHE_TTL_RANGE = (10..86_400)

    # -- Per-resource settings ----------------------------------------------------
    #
    # Provider settings live in core's serialized attrs hash — adding one is a
    # field here plus a line in the engine's parameter filter, never a schema
    # change. The keys keep the names the form, the API and the validators
    # already use. Writers normalize: blank stores as absent, text arrives
    # stripped, checkboxes arrive as real booleans.

    # Verifying the https peer certificate is fog's default and stays the
    # plugin's: an unset key answers true, the wire opt-out goes out only
    # when the operator switched it off.
    def hyperv_ssl_verify
      value = attrs[:hyperv_ssl_verify]
      return true if value.nil?

      value
    end

    def hyperv_ssl_verify=(value)
      attrs[:hyperv_ssl_verify] = ActiveModel::Type::Boolean.new.cast(value)
    end

    # The CA file an https endpoint's certificate is verified against, read
    # on the Foreman host where fog builds the trust store.
    def hyperv_ca_trust_path
      attrs[:hyperv_ca_trust_path]
    end

    def hyperv_ca_trust_path=(value)
      attrs[:hyperv_ca_trust_path] = value.to_s.strip.presence
    end

    # The operator's node→endpoint override map: one NODE = host[:port] line
    # per node this endpoint does not serve. Kept exactly as written.
    def hyperv_node_overrides
      attrs[:hyperv_node_overrides]
    end

    def hyperv_node_overrides=(value)
      attrs[:hyperv_node_overrides] = value.to_s.presence
    end

    # The auth transport pin: blank lets fog choose (a realm answers Kerberos,
    # a client certificate answers the certificate transport, Negotiate
    # otherwise).
    def hyperv_transport
      attrs[:hyperv_transport]
    end

    def hyperv_transport=(value)
      attrs[:hyperv_transport] = value.to_s.strip.downcase.presence
    end

    # The Kerberos realm, and the service class it asks a ticket for (fog
    # defaults the class to WSMAN when the key is absent).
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

    # Certificate transport: the pair Fog presents to an https listener that
    # authenticates by certificate, read on the Foreman host under the CA-file
    # rule, and the passphrase of a key that has one — stored, like every
    # other secret here, in this hash.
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
      attrs[:hyperv_key_pass]
    end

    def hyperv_key_pass=(value)
      attrs[:hyperv_key_pass] = value.to_s.presence
    end

    # The two WinRM wire waits, per resource: absent, the plugin's measured
    # defaults ride (WINRM_OPERATION_TIMEOUT / WINRM_RECEIVE_TIMEOUT).
    def hyperv_operation_timeout
      attrs[:hyperv_operation_timeout]
    end

    def hyperv_operation_timeout=(value)
      value = value.to_s.strip
      attrs[:hyperv_operation_timeout] = value.empty? ? nil : value.to_i
    end

    def hyperv_receive_timeout
      attrs[:hyperv_receive_timeout]
    end

    def hyperv_receive_timeout=(value)
      value = value.to_s.strip
      attrs[:hyperv_receive_timeout] = value.empty? ? nil : value.to_i
    end

    # How long this endpoint's cached listings live; absent, a cluster
    # endpoint gets the plugin's cluster lifetime and a stand-alone one gets
    # core's default.
    def hyperv_cache_ttl_seconds
      attrs[:hyperv_cache_ttl_seconds]
    end

    def hyperv_cache_ttl_seconds=(value)
      value = value.to_s.strip
      attrs[:hyperv_cache_ttl_seconds] = value.empty? ? nil : value.to_i
    end

    def client
      @client ||= note_endpoint_self_names(Fog::Compute.new(fog_client_options(url)))
    end

    # The one place a fog client's wire options are composed: the
    # endpoint client, the per-node routed clients and the pipeline's fresh
    # copies all get trust, the opt-out and the waits from here,
    # so a future wire option lands on every dial at once. The semantics that
    # used to sit at each site: the SAME trust the per-node compositions get —
    # over https these clients run the address read, the cluster reads and
    # test_connection against the very certificates hyperv_ca_trust_path
    # exists to verify (the revalidation row that caught the omission refused
    # with a bare SSLError before any composition decision was reached).
    # Absent the attribute, absent the option — the pre- build,
    # verbatim.: the opt-out ONLY — a resource that never opted out
    # keeps the pre- wire byte-identical and fog's own verified default;
    # it reaches every client or Test Connection would contradict the
    # checkbox. The waits ride on EVERY composed client — the operator's
    # per-resource pair when configured, the plugin's measured defaults
    # otherwise; these are the clients the stalled-cold-cmdlet finding is about.
    def fog_client_options(endpoint)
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
      options
    end

    private


    private


    # Each non-blank line must read NODE = host[:port]. The error names the
    # line's node verbatim, because the operator has to know WHICH line to
    # fix; the offending value rides in the message too.
    def hyperv_node_overrides_shape
      hyperv_node_overrides.to_s.each_line do |line|
        next if line.strip.empty?

        node, value = line.split('=', 2)
        if node.nil? || value.nil? || node.strip.empty? || value.strip.empty?
          errors.add(:hyperv_node_overrides, format(_('line %{line} is not NODE = host[:port]'), line: line.inspect))
          next
        end

        host, port = value.strip.split(':', 2)
        next if NODE_OVERRIDE_HOST.match?(node.strip) &&
                NODE_OVERRIDE_HOST.match?(host) &&
                (port.nil? || (NODE_OVERRIDE_PORT.match?(port) && port.to_i <= 65_535))

        errors.add(:hyperv_node_overrides,
                   format(_('for node %{node}: %{value} is not a bare host or host:port ' \
                            '(no scheme, no path, port 1-65535) — refused, not repaired'),
                          node: node.strip, value: value.strip.inspect))
      end
    end

    # The CA file the hardened per-node compositions verify against,
    # read on the FOREMAN host where fog builds the trust store. Absolute,
    # plain-path characters only, no `..` normalization games — refused at
    # save naming the value verbatim, the same discipline as the override.
    def hyperv_ca_trust_path_shape
      value = hyperv_ca_trust_path
      return if value.blank?

      return if CA_TRUST_PATH_SHAPE.match?(value) && value.split('/').exclude?('..')

      errors.add(:hyperv_ca_trust_path,
                 format(_('%{value} is not a plain absolute path (no spaces, no backticks, no ' \
                          'subshell characters, no .. segments) — refused, not repaired'), value: value.inspect))
    end

    # The transport pin is one of fog's names or nothing; free text here would
    # reach the wire as a transport the client then refuses at dial time.
    def hyperv_transport_choice
      return if TRANSPORT_CHOICES.include?(hyperv_transport.to_s)

      errors.add(:hyperv_transport,
                 format(_('%{transport} is not one of: negotiate, kerberos, ssl ' \
                          '(blank means the transport is chosen from what else is configured)'),
                        transport: hyperv_transport.inspect))
    end

    # The identities that name a transport partner: a realm and a service
    # class are built into host-side arguments, the certificate pair are read
    # on the Foreman host under the CA-file rule. All four blank is the normal
    # Negotiate configuration and nothing here fires.
    def hyperv_transport_identities
      [[hyperv_realm, :hyperv_realm], [hyperv_service, :hyperv_service]].each do |value, field|
        next if value.nil? || REALM_SHAPE.match?(value)

        errors.add(field, format(_('%{value} carries characters a realm or service class ' \
                                   'does not carry (letters, digits, dots and hyphens only)'), value: value.inspect))
      end

      [[hyperv_client_cert, :hyperv_client_cert], [hyperv_client_key, :hyperv_client_key]].each do |value, field|
        next if value.nil?
        next if CA_TRUST_PATH_SHAPE.match?(value) && value.split('/').exclude?('..')

        errors.add(field,
                   format(_('%{value} is not a plain absolute path (no spaces, no backticks, no ' \
                            'subshell characters, no .. segments) — refused, not repaired'), value: value.inspect))
      end
    end

    # The waits are seconds in range, and the receive strictly outlives the
    # operation; absent sides stand in with their defaults for the comparison,
    # because the pair that reaches fog always includes both.
    def hyperv_wire_waits
      [[hyperv_operation_timeout, :hyperv_operation_timeout],
       [hyperv_receive_timeout, :hyperv_receive_timeout]].each do |value, field|
        next if value.nil? || WIRE_WAIT_RANGE.cover?(value)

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
      return if value.nil? || CACHE_TTL_RANGE.cover?(value)

      errors.add(:hyperv_cache_ttl_seconds,
                 format(_('%{value} is not a lifetime in seconds between %{min} and %{max}'),
                        value: value, min: CACHE_TTL_RANGE.min, max: CACHE_TTL_RANGE.max))
    end
  end
end
