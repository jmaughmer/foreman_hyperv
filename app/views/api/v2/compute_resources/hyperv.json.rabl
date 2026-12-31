# frozen_string_literal: true

# Every setting that is not a secret. The key passphrase is left out on purpose, like core
# leaves out the password.
attributes :user, :set_console_password, :display_type,
           :hyperv_ssl_verify, :hyperv_ca_trust_path, :hyperv_node_overrides,
           :hyperv_console_overrides,
           :hyperv_transport, :hyperv_realm, :hyperv_service,
           :hyperv_client_cert, :hyperv_client_key,
           :hyperv_operation_timeout, :hyperv_receive_timeout,
           :hyperv_cache_ttl_seconds,
           :hyperv_vm_name_style,
           :hyperv_management_mode, :hyperv_scvmm_server,
           :hyperv_scvmm_port, :hyperv_scvmm_job_timeout
