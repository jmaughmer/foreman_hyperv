# frozen_string_literal: true

# Core renders this partial with the compute resource record itself, which is
# this provider's model (a ComputeResource subclass), so every per-resource
# setting — all of them serialized attrs accessors — answers as a plain
# attribute. The key passphrase is the one setting never named here, exactly
# as core never answers a compute resource's password.
attributes :user, :set_console_password, :display_type,
           :hyperv_ssl_verify, :hyperv_ca_trust_path, :hyperv_node_overrides,
           :hyperv_transport, :hyperv_realm, :hyperv_service,
           :hyperv_client_cert, :hyperv_client_key,
           :hyperv_operation_timeout, :hyperv_receive_timeout,
           :hyperv_cache_ttl_seconds
