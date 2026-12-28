## v0.3.0

### SCVMM management mode

- Add the SCVMM management mode to the Hyper-V compute resource: a
  management-mode selector plus server, VMM-service-port and job-timeout
  fields, stored in the resource's own attributes with refuse-don't-repair
  validators (the job timeout must sit strictly below the effective operation
  wait, the port in 1..65535, the server a bare host). Any edit to the
  connection invalidates every cached answer.
- Add the SCVMM fabric: a fingerprint-keyed, short-lived-cache-backed batched
  read (one shell cold, zero warm) whose typed readers answer the contract's
  sections, with slow-changing and fast-changing sections cached apart, and a
  failed read that is never cached. The placement listings —
  available_clusters, available_networks, available_storage_domains — answer
  from the fabric.
- Wire the SCVMM lifecycle: creates compose the machine, its NIC children and
  the pool grants under one job-group spine, validating placement scope and
  fabric membership before any wire. A create that outlives the synchronous
  window hands off to a "Wait for the SCVMM job to finish" task, which polls
  the job on its terminal vocabulary, reconciles the machine's UUID to its
  materialized identity, maps the adapters onto the host's interfaces, and
  powers the machine on once the job completes — answering indeterminate at
  its ceiling instead of dying on one failed poll. Nothing is torn down
  blindly: a failed create never removes the machine, and a destroy guards
  checkpoints fail-closed before any mutation.
- Route every SCVMM NIC mutation through the fail-closed fabric gates — VM
  network and cloud scope, VM Subnet membership, logical switch and port
  classification, isolation-aware VLAN, MAC allocation (dynamic, explicit
  static, or pool), static IP pools (subnet membership, address family, and
  an exhausted pool refusing before the wire), and NIC add/update/remove with
  grant revocation — all validated against the cached fabric before any wire.
- Save every adapter and disk change of an edited SCVMM machine in one remote
  call. All rows are checked before anything is written, a step that fails is
  named in the error, and an adapter added without a MAC address or a MAC
  address pool is refused, because it would get a dynamic address. The address
  that a pool or the adapter's own field gives is stored on the Foreman
  interface, and a MAC address changed in Foreman later is written to an adapter
  that first got its address from a pool. An adapter that SCVMM reports as
  Dynamic, or with another address than Foreman has, gets Foreman's address as
  Static at the next save while the machine is off.
- Remove the network adapter when an API update of the host removes an
  interface by its Foreman ID. The request used to delete the interface in
  Foreman and leave the adapter on the machine, unless it also named the
  adapter's own ID, wrote the flag as "1", and sent compute attributes. Other
  changes to such a row now reach the adapter as well, and so does a new MAC
  address on an SCVMM machine.
- Remove a disk or a network adapter when an API request marks it with true. Only
  the text "1" of the web form counted, so it stayed, and a new disk that was
  marked as removed was added.
- Accept the size of a disk as `size` or `size_bytes` in both modes. Each mode read
  only one of them, so growing a disk could succeed without growing it.
- Refuse a VLAN ID or a VLAN list with a value outside 1 to 4094 before a direct
  mode machine is changed.
- Change the machine as well when Foreman's interface API
  (/api/v2/hosts/:host_id/interfaces) adds, changes or removes an interface. It
  used to change Foreman only. If the machine refuses, Foreman keeps the old
  interface. An interface added with the MAC address of an adapter that the
  machine already has is linked to that adapter.
- Write a MAC address that is changed through the API to the adapter of a direct
  mode machine. Only an adapter without an address got one before.
- Refuse to remove the primary or provisioning interface of a managed host before
  the machine is changed. Foreman refused it only after the adapter was gone.
- Carry the machine settings the control plane can: dynamic memory (with its
  minimum and maximum), the high-availability ask, the cluster's preferred
  owners (in the cluster's priority order, never sorted), and virtual TPM in
  SCVMM mode. SCVMM TPM requires Generation 2, a machine that is off for
  changes, and SCVMM support for the `TPMEnabled` cmdlet parameter.
- Keep Secure Boot as it is when an SCVMM machine is saved from the web form.
  The form cannot show the current setting, and it used to turn Secure Boot off
  on every save. Choosing UEFI Secure Boot still turns it on.
- Accept VLAN 0, the value SCVMM reports for an untagged adapter, as no VLAN.
  An edit of an imported machine sends it back, and the save was refused.
- Find a machine that is not clustered on whichever cluster node has it, for the
  machine page, edits, power actions and deletes.
- Refuse to delete a host while a cluster node that could still have its machine
  does not answer. The machine used to stay behind, with the host gone from
  Foreman.
- Grey out the switches that the chosen Hyper-V host does not have. The form read
  the answer under a key that Foreman removes, so every switch stayed selectable.
- Offer every power action of Foreman: reset, power cycle and forced power off
  failed, and a soft reboot cut the power.
- Accept a host in a nested host group of the chosen SCVMM host group, and check
  that the path of a highly-available machine is really on a cluster shared
  volume. A path that only contained the name of a volume was accepted.
- Reach the other nodes of a cluster by name when the compute resource uses
  Kerberos. They were dialed by IP address, for which Kerberos has no ticket.
- Refuse dynamic memory whose startup memory is not between the limits before a
  direct mode machine is changed, as SCVMM mode already did.
- Link a new interface to the adapter on its switch, not to an adapter without a
  switch that happens to come first.
- Let a user with the `view_compute_resources` permission read `switch_hosts` and
  `scvmm_fabric`. Both answered 403 to everyone except administrators.
- Show the Delete link of a checkpoint only to users who may use it.
- Round-trip the SCVMM identity through the fog extensions: adapters carry
  their fabric keys (core's change-detect sees an SCVMM NIC change), and the
  input gate's identifier lists carry the fabric references, stricter than the
  wire.
- Add the API member routes the surfaces ride — the fabric answer (GET
  /api/v2/compute_resources/:id/scvmm_fabric, which answers a non-SCVMM
  resource, a direct-mode resource, and a failed fabric read each as 422 —
  never a 500) and the per-node switch membership (switch_hosts) — and extend
  the compute-resource show answer with the four mode fields; the key
  passphrase still never leaves the host.
- Ride the boot disk on an SCVMM-managed resource: the data plane keeps
  dialing the owning Hyper-V node directly while the control plane stays in
  sync — the node's address answers from the fabric (the operator's override
  map first, then the node's reported identity), storage roots derive from the
  fabric's shared volumes at zero extra shells, the per-machine hosting root
  is the machine's own reported location, and every node mutation is followed
  by the control plane's refresh (mandatory after the attach, best-effort
  after the eject).

### Console (VMConnect)

- Add Hyper-V VMConnect console support for direct, Failover Cluster, and
  SCVMM-managed compute resources with default `display_type` of `hyperv`
  (no database migration or per-resource opt-in required).
- Add the Web UI console view (`hosts/console/hyperv`) with an inline
  `Download RDP file` link, target host/port/VM ID details, and FreeRDP CLI
  command, plus the Console action on the Compute Resource VM list for running
  VMs.
- Add `GET /api/v2/compute_resources/:id/available_virtual_machines/:vm_id/console`
  authorized under core's `console_compute_resources_vms` permission.
- Add `hyperv_console_overrides` (`NODE = host[:port]`) on Hyper-V compute
  resources for environments where workstation VMConnect addresses or ports
  differ from WinRM management endpoints.
- Use the address of `hyperv_node_overrides` for the console of a machine on the
  node that the compute resource connects to, as for every other node.

### Direct mode and shared surfaces

- Check every identifier the forms and the URL carry before it reaches the
  hypervisor: virtual machine ids are GUIDs only, names and paths are held to
  the characters a real name has, and placement is answered from listings the
  endpoint itself reported.
- Assign static MACs everywhere: a create picks from the target node's
  administered range before the adapters exist, and Foreman's own MAC address
  synchronizes onto the machine before it powers on.
- Never give two adapters the same MAC address: neither two adapters of one
  machine, nor two machines that are created at the same time. The Foreman
  processes share the addresses they are about to use through the cache. With the
  file cache two processes can still pick the same address; see the README.
- Give an adapter that is added to an existing machine a static MAC address, and
  store it in Foreman. In direct mode it was dynamic, and Foreman had no address for
  it. The change is refused when the host has no free address.
- Respect a VLAN that an API request turns off when a machine is created in SCVMM
  mode. The VLAN ID that came with it was set anyway.
- Simplify the claims of running boot disk transfers. A transfer that was started
  by an older build is not taken over, so let running transfers finish before an
  upgrade.
- Remove the boot disk image from the Hyper-V host when a host is deleted during
  its build. It stayed there in both modes, and it can hold build tokens. In SCVMM
  mode it also stayed after a finished build when it lay in the machine's folder.
- Show the machine's checkpoints on the VM show page in both modes — the
  count rides the page's own fleet read, so a machine without checkpoints
  pays no extra shell — and remove one by its Delete button, behind the
  compute-resources-VMs destroy permission.
- Carry automatic failback for direct cluster machines: set once at create
  (after the cluster role add is proven) and editable afterwards; the control
  renders only where the cluster reports a role for the machine.
- Read a clustered resource's machines, switches and power status across the
  cluster concurrently instead of node after node, cache the cluster verdict
  and the fabric sections with the connection fingerprint as part of every
  key, and answer the Hosts page's power badge from one fleet read per node
  in every mode — never one read per machine.
- Add the optional placement path, the online disk expansion (a shrink and a
  fractional gibibyte refuse), and free-space labels on the storage dropdowns.
- Harden the boot-disk pull: the optional CA thumbprint setting (blank keeps
  the host's own certificate validation; a value that is not a SHA-256
  thumbprint refuses before the wire), bracketed IPv6 node overrides (the
  discovered addresses stay the documented IPv4-only dial), a five-megabyte
  async-pull threshold, and the resumable, nonce-named part file the host's
  fetch rides.
- Refuse a boot disk pull over http when a CA thumbprint is set, because http
  has no certificate to check. Without a thumbprint http still works and writes
  a warning to the log; the new setting hyperv_bootdisk_allow_http_pull
  (default true) can forbid it.
- Add the opt-in warm-session pool (hyperv_keep_session, default false): one
  idle WinRM session per Foreman process, reused by the next request to the
  same endpoint; off closes every session at request end.
- Escape the config-folder pre-flight's path literal through a single quoting
  owner: a typographic quote in a machine name can no longer close its own
  literal and run the tail as code under the WinRM account.
- Cast the submitted Secure-Boot flag in the writer that sends it: a raw-API
  create carrying '0' no longer writes Secure Boot on, and a raw-API edit
  naming Secure Boot without the form's selector writes too.
- Fix the VM form render for every Hyper-V resource (the volume partial's
  cluster read sat behind a private seam), the datastore key core documents
  for volumes_attributes surviving volume assignment, and the empty VLAN
  field normalizing to absence at the NIC-edit seam.

### Since the last release

- Support Foreman 5.0 and require Foreman 3.14 or newer. The firmware choice
  works with both forms of Foreman's firmware helper, which changed in 3.18.
- Fix new VMs never being started regardless of the "Power ON this machine"
  setting; select the VM generation from the chosen firmware; stop offering
  UEFI for BIOS-based machines; stop raising on VMs without network adapters.
- Fix rendering Hyper-V compute resources over the API (the provider-specific
  partial core renders was missing); implement the available_networks and
  available_clusters endpoints; report an error when the compute resource can
  not be reached instead of saving broken connections silently.
- Depend on the logging gem explicitly (a connection-time LoadError once
  winrm stopped bringing it in) and add the translation template.

### Safety valves and known boundaries

- The warm-session pool ships switched off (hyperv_keep_session).
- SCVMM virtual TPM requires Generation 2, a machine that is off for changes,
  and SCVMM support for the `TPMEnabled` cmdlet parameter.
- Template (image) provisioning is not part of this release: the capability
  stays off until its guest-OS-profile surface is verified against a live
  SCVMM server.
- Grow an SCVMM machine's disk when its size is the only change of the edit.
  The save used to succeed and change nothing.
- Address-from-pool is a documented headless-infeasible boundary on SCVMM
  2025's PowerShell surface — see docs/scvmm-addressing-boundary.md.
- Managed PXE/DHCP builds need an explicit MAC at create time; documented in
  the Operator Guide.

## v0.2.0 2026-06-11

- Replace firmware selection with common methods
- Fix lost VM association functionality
- Fix broken interface list
- Fix compute profile creation
- Fix host cloning
- Clean up VM config files on removal
- Increased fog-hyperv version requirement

## v0.1.1 2026-05-22

- Add support for Ruby 3.0

## v0.1.0 2026-05-21

- Lowercase the MAC addresses on NIC- as well as host level
- Fix license inconsistency
- Retarget onto newly rewritten fog-hyperv 0.1
- Support interface modification

## v0.0.4 2018-04-06

- Allow setting a VM-wide VLAN value
- Default to using the first available cluster if one exists
  - This allows the use of clustered machines, as long as all machines are set up with identical switch configurations
- Support the creation of legacy NICs for BIOS
  - Requires fog-hyperv 0.0.8 / d4bf0fcdef691573c25744c3f3930961d5f767d6

## v0.0.3 2018-01-15

- Fix association of VMs by MAC address (case issue)
- Fix over-eager secure boot setting access on unpersisted VMs
- Fix over-eager cluster iteration, ensure the hypervisor supports clusters first (Requires fog-hyperv v0.0.6)

## v0.0.2 2017-08-30

- Add Dynamic memory settings
- Add JS for disabling unavailable settings to improve UX
- Fix secure boot setting to actually apply
- Skip several unnecessary Hyper-V calls to improve performance
- Improve VM properties view to look a little better and house another few nuggets of information

## v0.0.1 2017-08-28

- Initial release