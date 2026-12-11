## v0.3.0

- Resolve the SCVMM async-create boundary in-gem: host-create orchestration
  defers core's synchronous NIC match and premature power-on while an SCVMM
  create job runs (the machine is `UnderCreation` and carries no hardware yet),
  and the "Wait for the SCVMM job to finish" task now owns the deferred pool
  grants, the UUID reconciliation, the NIC/MAC mapping onto the host's
  interfaces, and the post-create power-on. A NIC-less template reconciles
  cleanly. Managed PXE/DHCP builds (synchronous `setDHCP`/`setTFTP`) require an
  explicit MAC at create time — documented in the Operator Guide (ADR 0002).
- Give the SCVMM management mode its Web UI surface: the compute-resource
  form gains the management-mode selector and the server/port/job-timeout
  fields (the model's refuse-don't-repair bounds — 5..55 and strictly below
  the operation wait — surface from the validators, the form states them),
  and the show page gains the mode rows with their honest defaults. The VM
  form partials become thin mode gates over the new SCVMM arms: a base
  partial carrying the cloud-xor-host-group placement (the JS clears the
  other; the create gate stays the enforcement), the rating-resolved blank
  host, the mandatory placement path, the template/hardware-profile/storage-
  classification selects the :image capability adds, and the boot-disk
  writers the SCVMM form keeps — the storage roots answer the derived CSV
  roots; a NIC row carrying the VM Network with its isolation badge, the VM
  Subnet, the logical switch and port classification, the MAC type and pool,
  the IPv4/IPv6 types and static IP pools (Foreman's own address riding the
  grant first), and the manual VLAN the isolation rules gate; a disk row
  carrying the bus/lun/path/size the create's children ride. The new-machine
  preview answers the unsaved machine through core's contract without ever
  refusing placement — the scope is the create gate's — and the frozen verbs
  cannot carry (dynamic memory, TPM, preferred owners) the form never
  renders. The ES5 cascade fetches the fabric once per form render — cold
  one shell, warm none, the server-side render and the endpoint riding the
  same cache — and every cascade (cloud to networks and storage, VM network
  to subnets and VLAN visibility, subnet to static IP pools, logical switch
  to port classifications, address type to pool) reads off that one answer,
  failing open to the server-rendered choices. The empty VLAN field is the
  gate's own "no VLAN intent", normalized to absence at the NIC-edit seam;
  a manual VLAN asked at create is gated but rides the adapter's save path,
  fog's frozen create-children composition carrying no VLAN argument.
- Ride the boot disk on an SCVMM-managed compute resource: the data plane
  keeps dialing the owning Hyper-V node directly, while the control plane
  stays in sync. The node's address now answers from the fabric — the
  operator's override map first, then the node's FQDN (or reported computer
  name) from the cached fabric read, composed through the same scheme/port
  inheritance and TLS refusal ladder the direct mode rides, and the node
  client stays a direct-mode client so the data plane never changes shape.
  The storage roots derive from the cached fabric's shared volumes as the
  canonical cluster mount form at zero extra shells, and the per-machine
  hosting root is the machine's own reported location — the boot disk lands
  beside its config, refused before staging when no drive-rooted location
  answers. Every node mutation is followed by the control plane's refresh
  read so SCVMM never drifts: after the attach it is mandatory (a failed
  refresh re-raises naming the step and the build retries), after the eject
  it is best-effort (the built-callback save never blocks on a sync), and
  the ride's power-on rides the control plane's start verb. The plugin
  composes no boot-order write of its own — the refresh is a read, and the
  SCVMM-side boot-order write stays the documented fallback for the live
  check. Direct mode answers its own seams untouched on every verb.
- Wire the SCVMM lifecycle: the compute resource's create, edit, and destroy
  verbs now ride the SCVMM control plane behind the same prepended entry. The
  compound create validates the placement scope (a cloud xor a host group,
  and a named host inside the named scope) and the fabric membership of every
  named template, hardware profile, and storage classification before any
  wire, composes the NIC children under the job-group spine, and maps the
  answer three ways: a completed job returns the ready machine; a job
  outliving the sync window with a materialized machine hands off to the
  Dynflow ScvmmJobWait — which polls the job on the create poll's own
  terminal vocabulary, reconciles the machine's uuid to its materialized
  VMId, and runs the deferred power-on, answering indeterminate at its
  ceiling instead of dying on one failed poll; and an unmaterialized or
  transport-unknown outcome raises StrandIndeterminate carrying the job id.
  Nothing is torn down blindly: a failed create never removes the machine.
  Edit carries only the named changes the frozen verb can carry — a
  dynamic-memory, TPM, or preferred-owner ask is refused naming the key,
  never silently dropped. Destroy guards checkpoints fail-closed on the raw
  row before any mutation, then rides the removal (which releases the pool
  grants — the plugin never pre-revokes), and cleans the route and the
  bootdisk ride.
- Route every SCVMM NIC mutation through the seven fail-closed fabric gates —
  VM Network and cloud scope, VM Subnet membership (required on a
  software-defined network, or a VLAN network carrying more than one subnet),
  logical switch and port classification attachment, isolation-aware VLAN (a
  manual 802.1Q is refused on a software-defined or external network, and a
  VLAN-backed network takes its VLAN from the chosen subnet), MAC allocation
  (dynamic, explicit static, or pool — the direct host-range walk never runs
  in this mode), Static IP pools (subnet membership, address family, and an
  exhausted pool refusing before the wire), and NIC add/update/remove with
  grant revocation — all validated against the cached fabric before any wire.
  The grants couple the way the probe records them: the MAC grant targets an
  already-created adapter, the IP grant carries Foreman's address first, and
  a removal or a re-pool revokes the granted addresses before it touches the
  adapter.
- Round-trip the SCVMM identity through the fog extensions: the adapter's
  compute_attributes carries its fabric keys (so core's change-detect sees
  an SCVMM NIC change and the edit form round-trips), the server's
  compute_attributes carries the SCVMM identity keys, and the input gate's
  GUID/NIC/HDD lists carry the fabric references and the SCVMM disk keys —
  the fabric references GUID-only at the plugin's gate, stricter than the
  wire. Direct-mode answers stay byte-identical.
- Add the SCVMM management mode to the Hyper-V compute resource: four settings
  (management mode, SCVMM server, VMM service port, job-timeout window) stored
  in the resource attrs with refuse-don't-repair validators — the job timeout
  must sit strictly below the effective operation wait, the port in 1..65535,
  the server a bare host fog's own rule accepts — and the three fog options
  attach to the PRIMARY client only, so a per-node client stays a direct-mode
  client and the data plane never changes shape. The connection fingerprint
  carries mode/server/port, so any edit invalidates every cached answer.
- Add the SCVMM fabric: a fingerprint-keyed, short-lived-cache-backed batched
  read (one shell cold, zero warm) whose typed readers answer the contract's
  fifteen sections, and a failed read that is never cached. The placement
  listings — available_clusters, available_networks, available_storage_domains
  — answer from the fabric, and the id available_clusters emits round-trips
  through available_storage_domains the way the direct-mode cluster guid does.
- Add the scvmm_fabric API member route
  (GET /api/v2/compute_resources/:id/scvmm_fabric), which answers a non-Hyper-V
  resource, a direct-mode resource, and a fabric read that failed each as 422 —
  never a 500 — and renders the fabric under its own key.
- Route the SCVMM mode's entry branches through a prepended module so the
  resource class stays at its per-file cap: capabilities gain :image (the
  template/hardware-profile surface), the connection probe is the
  server-info read and never the Get-VMHost WQL the direct arm dials, and the
  create/destroy/new-machine verbs refuse until the lifecycle is wired. The
  SCVMM machine listing is one shell with no per-node fan-out, and the
  find-by-uuid read warms the cluster route with the owning node's FQDN.
- Extend the API's compute-resource show answer with the four SCVMM settings;
  the key passphrase still never leaves the host.
- The VM form's volume partial reads `endpoint_cluster` on the compute
  resource, and that read shipped against a method sitting in the private
  section — every VM form a Hyper-V resource renders, create or edit,
  clustered or stand-alone (the call runs before any cluster gate and
  outside the partial's rescue), would have 500'd with `NoMethodError` at
  render, and no unit test could have caught it, because the suite reaches
  private reads through `send` and this fork has no view harness. The read
  now sits in the
  public section with the other reads the forms make, and one test pins
  every read the views and helpers call on the resource with
  `respond_to?` — the only gate for the view's call shape
- The VM form can now name the placement target: the Hyper-V volume partial
  carries a Shared-volume select whose choices are the cluster's PLACEABLE
  shared volumes (the same offered set placement and the membership check
  use — a volume the cluster declines is not offered, and the create's
  refusal names its reason if asked anyway), refilled per cluster from
  core's nested `available_clusters/:cluster_id/available_storage_domains`
  when the Cluster select changes — the hidden Add-Volume template refilled
  too, so volumes added after a cluster change are born with the current
  choices — and a refill that fails leaves the server-rendered choices
  standing rather than offering nothing. Placement's two consumers of
  `volumes_attributes[*][:datastore]` now read the form's blank as the
  ABSENCE of an instruction (`.presence`): the blank submits `''`, which
  would otherwise reach the membership check as a volume named `''` and
  refuse every form create that left the select alone
- Say which switches a NODE actually has, early and in every place that
  answers the question (option C+A-lite+B). The VM form's switch dropdown
  answered three different questions depending on the path — the endpoint
  node's list with that node's GUIDs, the union of the cluster's node names
  with per-node membership computed and discarded, and fog's post-create
  `Get-VMSwitch -Name` raise naming neither switch nor node — so a doomed
  node/switch combination cost the whole form.
  Now: the node fan-out tells silence from emptiness (a read that raised
  holds nil, never the `[]` that let one down node shrink the union's shared
  set and log every switch as missing there); `switch_hosts_map` keeps the
  per-node membership and the plugin's FIRST API route,
  `GET /api/v2/compute_resources/:id/switch_hosts`, serves it with the
  endpoint's `{id, name}` pairs alongside (GUIDs do not survive to fog,
  names do); the host-change hook finally does its TODO, dimming —
  fail-open on every silence — what the chosen node is proven to lack; and
  the create gate refuses, before the machine exists, an attach to a switch
  the named owner node's completed read lacks, naming switch, node, and
  what the node does answer
- Cast the submitted Secure-Boot flag in the writer that sends it to the
  host: a raw-API create carrying `secure_boot_enabled: '0'` met a
  truthiness test, and `'0'` is truthy Ruby, so `-EnableSecureBoot On` was
  written onto a machine that asked out of Secure Boot — while the bootdisk
  create seam cast the same string and answered off, leaving the seam's
  answer and the endpoint's verb disagreeing on one value until the ride
  gate later refused that machine. A
  raw-API edit naming Secure Boot without the form's firmware selector now
  writes too (it used to answer 200 and change nothing),
  and the per-volume `datastore` key core documents for
  `volumes_attributes` survives `new_vm`'s volume assignment instead of
  dying `undefined method 'datastore='` — placement already read meaning
  from that key in the request hash (membership check, volume selection);
  the accessor rides it on the model, and fog never persists it (the
  `iso_upload_storage` pattern)
- Read a clustered resource's virtual switches CONCURRENTLY instead of one
  node after another: a cold node switch read costs ~4-5 RTT of its own, so
  the sequential per-node loop serialized a four-node cluster's cold host-form
  and /available_networks calls into ~15-20 s of pure wire time at the
  satellite budget this fork documents. Each
  read rides its own fog client — reachable nodes compose one per node up
  front, and a node read through the endpoint after failing WinRM is handed
  a fresh endpoint client for the fan-out — so the reads now run on the same
  bounded pool the cluster's instance listing uses; the union, the per-node
  cache, the missing-switch warnings and the fail-soft — a node that cannot
  answer costs its switches and nothing else — are unchanged, and the
  answer's order stays the order the cluster names its nodes no matter which
  node answers first
- Escape the config-folder pre-flight's path literal through fog's single
  `PsQuote` owner instead of a site-local doubling of the ASCII apostrophe:
  the PowerShell tokenizer ends a single-quoted literal at all five quote
  characters (ASCII and the four typographic single quotes), the folder-name
  rule allows them all, so a legal machine name like `lab’vm2` closed its own
  literal at the pre-flight — and a crafted name carrying a typographic quote
  followed by `;` `(` `)` ran the tail as code under the WinRM account
- Refuse virtual machine creates, destroys and disk removals on every Hyper-V
  compute resource until the reviewed cluster-safe enablement has merged, and
  check every identifier the forms and the URL carry before it reaches the
  hypervisor: virtual machine ids are GUIDs only, names and paths are held to
  the characters a real name has, placement is answered from listings the
  endpoint itself reported, and nothing the operator types is ever asked of
  the host as a filter
- Fix the SCVMM create + grant seams against the measured live surface
  (7.2b/7.3): the NIC children compose under the JobGroup spine without
  `-VMHost`; the submitted Secure-Boot and job-status strings are cast to the
  shapes the cmdlets answer; and the pool-family grant/revoke paths are
  rewired to the live `Grant-SCIPAddress` / `Revoke-SCIPAddress` surface
  (the grant names the adapter by object type + id, the revoke resolves the
  allocation by address and returns it) — the create-time NIC child carries
  no pool parameter; the pools ride the post-create grants
- Delete the unsatisfiable `:cloud_scope` create branch (7.3): the phantom
  gate refused every cloud-named create the fabric could not satisfy; the
  refusal and the NIC-less cloud-named create are both live-proven through
  the phase's first fully-green chain
- Document the SCVMM addressing boundary for operators
  (`docs/scvmm-addressing-boundary.md`): MAC-grant addressing
  (explicit static MAC + the pool grant coupling) is live-proven to Running
  with its NIC reconciled; address-from-pool needs a VM Subnet tie the
  headless SCVMM 2025 PowerShell surface cannot seed (measured: every
  `New-SCVMSubnet` shape refused; the subnet space is global; every
  `New-SCStaticIPAddressPool` parameter set is anchored) — a real limitation,
  at least headless, partly lab-specific; the README cross-references it

## v0.2.2 2026-11-16

- Fix rendering Hyper-V compute resources over the API, the provider specific
  rabl partial core renders for every provider was missing
- Implement available_networks, the API endpoint used to list virtual switches
  raised "Not implemented for Hyper-V"
- Implement available_clusters, the API endpoint used to list Hyper-V
  failover clusters raised "Not implemented for Hyper-V"
- Report an error when the compute resource can not be reached, broken
  connections were saved silently and "Test Connection" always succeeded
- Depend on the logging gem, fog-hyperv requires it without declaring it and
  winrm 2.4 stopped bringing it in, so connecting failed with a LoadError

## v0.2.1 2026-11-15

- Support Foreman 5.0
- Require Foreman 3.14 or newer
- Fix new VMs never being started, regardless of the "Power ON this machine" setting
- Select the VM generation from the chosen firmware
- Fix firmware selection offering UEFI for VMs that are BIOS based
- Fix VMs without network adapters raising an error
- Add a translation template for the strings the plugin adds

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
