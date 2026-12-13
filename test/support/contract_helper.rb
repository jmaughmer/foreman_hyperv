# frozen_string_literal: true

# Contract-verified test doubles. Ad-hoc Struct/stub doubles drifted
# from the real Fog::Hyperv::Compute::Real and Host::Managed classes — that
# drift caused a long run of regressions the suites could not see, including
# the private endpoint_cluster crash. The interface list lives in
# ../hyperv-sandbox/docs/contracts/fog-foreman-interface.md and must be updated
# FIRST when either repo changes a public seam method.
module ContractHelper
  # Every stubbed method must exist AND be public on the real class — a double
  # that quietly calls a private method is how the endpoint_cluster 500 escaped
  # 6 green Bootdisk PRs.
  def verify_public_contract!(real_class, *methods)
    methods.each do |m|
      assert real_class.public_method_defined?(m),
             "Contract drift: #{real_class}##{m} is missing or not public"
    end
  end

  def verify_class_contract!(klass, *methods)
    methods.each do |m|
      assert klass.respond_to?(m),
             "Contract drift: #{klass}.#{m} is missing or not public"
    end
  end

  # Parameter-shape contract: a name-only check still passes when a double
  # answers a renamed keyword or a moved positional, so compare the full
  # `parameters` list of every seam on both sides.
  def verify_signature!(real_class, double_class, *methods)
    methods.each do |m|
      assert_equal real_class.instance_method(m).parameters,
                   double_class.instance_method(m).parameters,
                   "Contract drift: #{double_class}##{m} does not take #{real_class}##{m}'s parameters"
    end
  end

  # The fog client surface the plugin consumes today (keep in sync with the
  # contract document; extend both together, never one).
  # Two names this list once carried are NOT fog client methods and came out
  # the day verify_fog_double! first ran (dead letters cannot fail):
  # create_vm is Foreman's ComputeResource contract, which the plugin
  # implements on top of the `servers` collection and the Server model;
  # switch_hosts is the plugin's own API route and JSON field, backed by
  # switch_hosts_map reading `switches`.
  # The three SCVMM management-mode reads joined when the plugin began
  # consuming them (the read-path phase), the fourteen lifecycle/NIC/
  # pool/disk requests joined with the lifecycle phase: the compound create
  # and its answer map, the edit/removal/power verbs, the job read behind the
  # Dynflow wait, the NIC CRUD with its grant coupling, and the disk add/
  # removal. refresh_scvmm_vm joined with the bootdisk phase (the hybrid
  # sync — attach mandatory, eject best-effort). The 0.3.0 remediation
  # extended the list (contract first): the power-status fan-out reads
  # (get_scvmm_vm_states/get_vm_states), the one-script create finisher, the
  # batch adapter MAC read, the disk expand verb (now wired into Edit Host),
  # the compound direct/cluster create, the checkpoint visibility/cleanup
  # pair in both modes, and the warm-session pool's reuse gate (reusable? —
  # a capability probe, not a request: the double answers it from the same
  # answers hash the scripted requests ride). The nine without a fog
  # implementation yet are an annotated red on the Real-class leg until the
  # 0.3.0 fog surface lands — the red names the pending work, it never hides
  # drift.
  FOG_CLIENT_CONTRACT = %i[
    servers clusters cluster_nodes cluster_virtual_machine_roles
    hosts switches local_host_names supports_clusters?
    run_cmd run_wql get_vm_network_adapter get_vm_dvd_drive eject_vm_dvd_drive attach_vm_boot_dvd vhds
    fetch_url_to_path remove_file remove_files set_cluster_virtual_machine_role_owner_nodes
    set_cluster_virtual_machine_role_auto_failback remove_cluster_virtual_machine_role
    get_scvmm_server_info get_scvmm_fabric get_scvmm_vm
    new_scvmm_vm set_scvmm_vm remove_scvmm_vm start_scvmm_vm
    get_scvmm_vm_display_summary get_scvmm_job
    add_scvmm_vm_network_adapter set_scvmm_vm_network_adapter remove_scvmm_vm_network_adapter
    grant_scvmm_mac_address grant_scvmm_ip_address revoke_scvmm_ip_address
    add_scvmm_vm_hard_disk_drive remove_scvmm_vm_hard_disk_drive refresh_scvmm_vm
    get_scvmm_vm_states finish_scvmm_vm get_scvmm_vm_network_adapters
    expand_scvmm_vm_hard_disk_drive get_vm_states new_vm_compound
    get_vm_checkpoints remove_vm_checkpoint get_scvmm_vm_checkpoints
    remove_scvmm_vm_checkpoint reusable?
  ].freeze

  def verify_fog_double!(double)
    # The provider's service class is Fog::Hyperv::Compute (the constant
    # Fog::Compute::Hyperv::Real this line first named does not exist — a dead
    # letter helper could hide even its own NameError until a test called it).
    # And the collection readers (servers, clusters, …) are only materialized
    # onto Real when fog-core AWAKENS the service — the first client built.
    # The double shadows a live client, so verify the awakened shape: one
    # throwaway construction, whose connect builds the WinRM object without
    # dialing anything until a command runs.
    unless Fog::Hyperv::Compute::Real.public_method_defined?(:servers)
      # The awakening runs fog's service .new, which takes the MOCK branch
      # whenever anything earlier called Fog.mock! — and the mock branch
      # never materializes the readers onto Real. Step out of mocking for
      # the one throwaway construction, then put the coat back on: the
      # suite's mocked world must not notice this helper ran.
      was_mocking = Fog.mocking?
      Fog.unmock! if was_mocking
      begin
        Fog::Hyperv::Compute.new(hyperv_endpoint: 'http://contract.invalid:5985/wsman',
                                 hyperv_username: 'contract', hyperv_password: 'contract')
      ensure
        Fog.mock! if was_mocking
      end
    end
    verify_public_contract!(Fog::Hyperv::Compute::Real, *FOG_CLIENT_CONTRACT)
    FOG_CLIENT_CONTRACT.each do |m|
      assert double.respond_to?(m), "fog double is missing ##{m}"
    end
    double
  end
end
