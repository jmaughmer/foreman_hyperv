# Foreman Hyper-V

[![Gem Version](https://badge.fury.io/rb/foreman_hyperv.svg)](https://badge.fury.io/rb/foreman_hyperv)

Microsoft Hyper-V compute resource for Foreman.

Uses the [`fog-hyperv`](https://github.com/ananace/fog-hyperv) gem.

## What is supported

One compute resource manages one of these:

* a **stand-alone Hyper-V host**
* a **failover cluster**, through any one of its nodes
* a **System Center Virtual Machine Manager (SCVMM) server**, and the hosts and
  clusters it manages

The first two are *direct mode*. The third is *SCVMM mode*. You choose the mode with
**Management mode** on the compute resource.

### New in 0.3.0

* **SCVMM mode**: create, edit, power and delete machines through an SCVMM server.
* **Failover clusters**: machines on every node, placement on shared volumes, preferred
  owners and automatic failback. A machine is found on the node that has it now.
* **Boot disk provisioning**, for networks without PXE or DHCP. The Hyper-V host
  fetches the image itself, also over slow links.
* **Console** through VMConnect, for Windows, Linux and macOS workstations.
* **Virtual TPM**, and **checkpoints** that you can list and delete.
* **Static MAC addresses** for every adapter, always the same in Foreman and Hyper-V.
* **Interface API**: adding, changing or removing an interface changes the machine too.
* **Disks**: grow a disk while the machine runs, and see the free space of a volume.
* **Kerberos and client certificate logon**, and certificate checks for HTTPS.
* **Foreman 3.14 – 3.19 / 5.0** and **Katello 4.21** support.

### Features by mode

| Feature | Direct mode | SCVMM mode |
|---|---|---|
| Create, edit and delete machines | Yes | Yes. A create runs as an SCVMM job, and Foreman follows it in a task |
| Power on, off, reset, power cycle and soft reboot | Yes | Yes |
| Network (PXE) provisioning | Yes | Yes, with a MAC address you enter |
| Boot disk provisioning, full or light image | Yes | Yes |
| Clone a template | No | Yes, a VM template of the SCVMM library |
| Placement | Cluster, host, shared volume | Cloud, host group or host, storage classification, placement path |
| Generation 1 (BIOS), Generation 2 (UEFI), Secure Boot | Yes | Yes. A clone has the generation of its template |
| Virtual TPM (Generation 2) | Yes | Yes, while the machine is off |
| Dynamic memory | Yes | Yes |
| Preferred owners of a clustered machine | Yes, on an existing machine | Yes, in order of priority |
| Automatic failback | Yes | No |
| High availability setting | From the placement | Yes, or automatic |
| Add and remove disks, grow a disk | Yes | Yes |
| Add, change and remove network adapters | Yes | Yes |
| VLANs | Access, trunk and private | From the VM subnet, or a VLAN ID on a network without isolation |
| Static MAC addresses | From the host's range, or the one you enter | From an SCVMM pool, or the one you enter |
| List and delete checkpoints | Yes | Yes |
| Console (VMConnect) | Yes | Yes |
| Associate existing machines with Foreman hosts | Yes, by MAC address | Yes, by MAC address |

Connections to WinRM can use NTLM, Kerberos or a client certificate, over HTTP or HTTPS.

### Not supported

* Foreman's image provisioning method (**Image Based**). In SCVMM mode, choose a VM
  template on the machine form instead.
* Creating or restoring checkpoints, saving or pausing a machine, and live migration
  from Foreman.
* Making a disk smaller, or moving it after it was created.
* Private VLAN mode while a machine is created. Set it on the existing machine.
* Dynamic MAC addresses. Every adapter is static.
* A cluster name or cluster IP address in the URL. Use one of the nodes.
* A console inside the browser. The console opens in an RDP client on your
  workstation, which must reach the Hyper-V host on TCP 2179.
* IP addresses from an SCVMM pool are limited; see
  [SCVMM addressing](docs/scvmm-addressing-boundary.md).

[CHANGELOG.md](CHANGELOG.md) has the full list of changes in 0.3.0.

### Upgrading to 0.3.0

* Upgrade `fog-hyperv` to 0.3 together with the plugin, and restart the Foreman
  services.
* Foreman 3.14 or newer is required.
* Let running boot disk transfers finish first. The new version does not take over a
  transfer that an older one started.
* The certificate of an `https` endpoint is now checked. Make sure that the Foreman
  host trusts it. Otherwise set `hyperv_ca_trust_path`, or turn off
  `hyperv_ssl_verify`, on the compute resource right after the upgrade.
* A new machine gets the short host name. Set `hyperv_vm_name_style` to `fqdn` to keep
  the domain in the name.
* Existing compute resources stay in direct mode.

## Before you start

Use the full DNS name of a host in the URL. Kerberos and certificate checks need a
name, and usually do not work with an IP address.

If you're using SELinux, Foreman needs to open the WinRM port. 5985 falls
inside the `vnc_port_t` range (5900-5999), so `foreman_rails_t` is not allowed
to connect to it and compute resources fail with a `Permission denied` connect
error while `ausearch -m avc` reports
`denied { name_connect } ... tcontext=vnc_port_t`. The broad solution is the
connect_all boolean: for Foreman 2.0 and earlier run
`setsebool -P passenger_can_connect_all 1`, for Foreman 2.1 and later
`setsebool -P foreman_rails_can_connect_all 1`. To stay narrow, allow just the
WinRM ports through a local policy module instead:

```console
ausearch -m avc -ts recent | audit2allow -m foreman_winrm > foreman_winrm.te
checkmodule -M -m -o foreman_winrm.mod foreman_winrm.te
semodule_package -o foreman_winrm.pp -m foreman_winrm.mod
semodule -i foreman_winrm.pp
```

## Hyper-V host prerequisites

The compute resource authenticates over WinRM, so on every host that should be
managed:

* `winrm quickconfig`. Prefer HTTPS (TCP 5986) with a real certificate where a
  CA exists. Over plain HTTP, `AllowUnencrypted` is **not** required:
  `ruby-winrm`'s `:negotiate` / `:kerberos` transports seal the SOAP payload
  themselves, and only Basic auth needs
  `winrm set winrm/config/service '@{AllowUnencrypted="true"}'`. Enable it only
  if HTTP + Negotiate fails without it.
* an inbound firewall rule for TCP 5985 (5986 for HTTPS), ideally scoped to the
  Foreman server's address
* a service account in the local *Administrators* group. *Hyper-V
  Administrators* plus *Remote Management Users* is not enough: a WinRM logon
  is a network logon and Hyper-V rejects its un-elevated token with an
  "authorization policy" error on every cmdlet. **LOCAL (non-domain) accounts
  over NTLM additionally need `LocalAccountTokenFilterPolicy=1`** — a deliberate
  UAC relaxation, not a default; domain accounts under Kerberos avoid it. Both
  are covered in the
  [`fog-hyperv` documentation](https://github.com/ananace/fog-hyperv#troubleshooting)

## Testing/Installing

Follow the Foreman manual for
[advanced installation from gems](https://theforeman.org/plugins/#2.3AdvancedInstallationfromGems) for `fog-hyperv`
and `foreman_hyperv`.

On STIG-hardened EL9 hosts where `root` uses a restrictive `umask` (such as `0027` or `0077`), run
`umask 0022` before installing gems so `/usr/share/gems`, `/usr/local/share/gems`, `/usr/lib64/gems`,
and `/usr/local/lib64/gems` remain readable by the `foreman` and `foreman-proxy` service accounts.

## Operator Guide

### Prerequisites

* Foreman 3.14 or later (verified against Foreman 3.19 / Katello 4.21 and Foreman 5.0) with the `foreman_hyperv`
  plugin installed.
* `fog-hyperv >= 0.3.0.a, < 0.4`, as declared by the current gemspec. The
  prerelease-aware floor excludes published 0.2.x builds while allowing the
  0.3.x line; the release step changes this to `~> 0.3` only after fog 0.3.0
  is published. Clustered creates, disk removals and VM destroys depend on
  behaviours a matching build answers; an older fog answers fewer and refuses
  those operations, naming what is missing. The remedy is the gem version the
  gemspec declares plus a Foreman service restart.
* WinRM on every managed node: HTTPS on TCP 5986 (preferred), or HTTP on TCP
  5985 with Negotiate or Kerberos.
* The service-account and firewall rules of *Hyper-V host prerequisites*.

### Compute-resource form fields

* **URL** — the endpoint, e.g. `https://node1.example.com:5986`. Routed
  per-node clients reuse its scheme and port and swap in the node identity.
  The URL must address a single physical node's own name or address;
  floating cluster IP/VIP endpoints are not supported.
* **User / password** — the WinRM credentials.
* **`hyperv_transport`** — how Foreman logs on: Negotiate (NTLM), Kerberos or a client
  certificate. Automatic, the default, takes Kerberos when a realm is set, the
  certificate when only a certificate is set, and Negotiate otherwise. Microsoft is
  phasing out NTLM, so prefer Kerberos in a domain.
* **`hyperv_realm`**, **`hyperv_service`** — the Kerberos realm, and the service class
  when the listener does not use `WSMAN`. `ruby-winrm`'s `:kerberos` transport
  (`HttpGSSAPI`) uses MIT Kerberos GSSAPI directly rather than running `kinit` with
  the stored password: configure a client keytab (`KRB5_CLIENT_KTNAME=/etc/foreman/hyperv.keytab`,
  mode `0640`, group `foreman`) and `KRB5CCNAME=MEMORY:` via systemd drop-ins on
  `foreman.service` and `dynflow-sidekiq@.service` so MIT Kerberos acquires and
  renews tickets automatically (also required on FIPS-enabled hosts where NTLM/MD4
  is blocked).
* **`hyperv_client_cert`**, **`hyperv_client_key`**, **`hyperv_key_pass`** — absolute
  paths on the Foreman host to the client certificate and its key, and the passphrase
  of the key. They need an https URL.
* **`hyperv_vm_name_style`** — the name of a new machine: `short` (`web1`, the default)
  or `fqdn` (`web1.example.com`). Existing machines keep their names.
* **`hyperv_ssl_verify`** — on by default: an https endpoint is dialed only
  when its certificate verifies. Switching it off is a deliberate,
  per-resource choice; verification then stays off for the resource's own
  client (Test Connection included) and every routed node client, and https
  composes for any identity, IPv4 included.
* **`hyperv_ca_trust_path`** — absolute path on the Foreman host to a CA
  bundle PEM that node certificates are verified against. Kerberos connections do
  not use it: there the CA must be in the system's trust store.
* **`hyperv_node_overrides`** — one `NODE = host[:port]` line per node whose
  address the endpoint does not serve:

  ```
  node1 = 192.0.2.11
  node2 = node2.example.com:5985
  node3 = 198.51.100.24:5986
  ```

  A bare host, `host:port`, or a bracketed IPv6 target (`[2001:db8::1]:5986`)
  — never a scheme, never a path; anything else is refused on save, not
  repaired. Addresses the cluster DISCOVERS stay IPv4-only.
* **`hyperv_console_overrides`** — one `NODE = host[:port]` line per Hyper-V
  host whose workstation-reachable VMConnect console address or port differs
  from its WinRM address (defaults to TCP 2179 when no port is given). Uses the
  same bare-host, `host:port`, or bracketed IPv6 syntax as
  `hyperv_node_overrides` and is refused on save if malformed.
* **Operation / receive timeout** — the WinRM waits, see *Slow links*.
* **`hyperv_cache_ttl_seconds`** — per resource, 10–86400 s: overrides the
  fabric and listing caches' short-lived defaults. Every cache key carries the
  connection fingerprint, so any credential or endpoint edit re-reads live.
* **`hyperv_management_mode`** — SCVMM fields: `direct` (the default — the
  endpoint is a Hyper-V host) or `scvmm` (the endpoint is an SCVMM server and
  every machine verb rides the control plane).
* **`hyperv_scvmm_server`** — SCVMM mode only: a bare host name (no scheme, no
  path) the VMM service answers on; refused on save, never repaired. Blank, the
  default, is the server in the URL.
* **`hyperv_scvmm_port`** — SCVMM mode only: the VMM service port (1–65535, default
  8100).
* **`hyperv_scvmm_job_timeout`** — SCVMM mode only: how long the create's job
  wait polls (60–7200 s, default 1800). It is independent of the WinRM
  operation timeout.

### Setting up SCVMM mode

1. Set the **URL** to the WinRM endpoint of the VMM server, and the user to an account
   that may manage the fabric.
2. Set **Management mode** to *SCVMM management server*. Leave **SCVMM server** blank
   when the VMM service runs on the host in the URL.
3. Use **Test Connection**, and save.
4. For boot disks, Foreman also connects to the Hyper-V node that has the machine, with
   the same account. Give that account the rights of *Hyper-V host prerequisites* on
   the nodes.

On the machine form, choose a cloud or a host group, or name a host. Without a host,
SCVMM rates the hosts and places the machine. Then clone a VM template, or create a blank
machine, optionally with a hardware profile.

### Static MAC addresses

Every adapter is static. It gets the MAC registered in Foreman, or a free one from
the host's own range. Creates that run at the same time keep apart by claiming an
address in `Rails.cache` for one hour, so the range should hold more addresses than
the machines you create in an hour. How well that works depends on the cache store:

* **Redis** — no two creates get the same address.
* **File store** — the check and the write are two steps, so two creates that claim
  within the same moment can still collide. All Foreman processes must share the
  directory.
* A store private to one process protects only that process.

SCVMM creates take their address from an SCVMM pool. In the rare case that two creates pick
the same address, SCVMM refuses one of them: its *Wait for the SCVMM job to finish* task fails
with `MacAddressUnavailable`. Delete that host and create it again under another name, or enter
a MAC address.

Nothing protects against other tools that create machines on the same host.

An adapter that is added to an existing machine gets its address in the same way. When the
host has no free address or does not name its range, the change is refused until you enter an
address.

### Cluster versus stand-alone endpoints

Cluster membership is detected, not configured, from the endpoint's own reads;
the verdict is cached per resource and connection fingerprint (Rails.cache,
never a database table), so a credential or endpoint edit reads it live. A
stand-alone resource answers from its endpoint alone. A clustered resource
learns the other nodes' unqualified names from cluster reads and routes
per-node work through `hyperv_node_overrides` or the address the cluster gives
that node; a node with neither is refused its per-node reads, fail-closed.
With Kerberos, which has no tickets for IP addresses, a node is dialed by its
full name in the domain of the endpoint. Use a node's full name in the URL.

Foreman 5.0 has no `compute_resources/:id/test` endpoint and hammer does not
list the provider, so verify resources over the API:

```console
curl -k -u admin 'https://foreman.example.com/api/compute_resources/1/available_networks'
curl -k -u admin 'https://foreman.example.com/api/v2/compute_resources/1/switch_hosts'
```

`available_networks` reads every node and answers the union of virtual-switch
names — the quickest end-to-end check of credentials, host permissions and
SELinux. `switch_hosts` answers the switch NAMES per node: the machine form
dims options a node's completed read proves absent, and the create gate
refuses a node/switch pair that node lacks. A `null` node means its read did
not answer, never "no switches".

### Boot-disk pull

Opt-in through `hyperv_bootdisk_pull_root` and `hyperv_bootdisk_staging_root`
(blank keeps transfers dormant), the optional
`hyperv_bootdisk_pull_base_url` (blank derives it from the unattended URL),
and `hyperv_bootdisk_async_pull_mb`. On multi-node Foreman both roots must be
on storage every web process can read.

Per machine: `bootdisk_mode` — `light` (a small config image, the machine
fetches its kernel) or `full` (a complete ISO, the default; `light` is always
an explicit choice, never inferred from firmware or generation) — and
`iso_upload_storage`, a storage root the host reports (blank rides the root
the machine is placed on). A rebuild must re-pass `iso_upload_storage` in the
same request. The machine must be Off for the attach, which writes DVD-first
into the boot order: the operator's move is one reboot after a create, one
start after a rebuild. Power On, from the host page or the compute resource's
Virtual Machines list, waits for the transfer and powers the machine on once
the disc is attached. A transfer whose task stopped is retired, and the host
must be rebuilt.

The node pulls `/bootdisk-pull/<nonce>.iso` and verifies HTTP status, byte
count and sha256 before moving it into place; confidentiality is whatever the
wire provides, so serve the pull over TLS where clear text is unwelcome — or
set `hyperv_bootdisk_pull_ca_thumbprint` (global, blank default) to the
SHA-256 thumbprint (64 hex digits) of the server certificate or of the CA that
issued it. The host then verifies the pull server against it before it fetches;
with a CA thumbprint the host name and the dates of the certificate must be
right as well. A blank value keeps the host's
own certificate validation, and a value that is not a thumbprint refuses the
transfer before the wire. Images larger than `hyperv_bootdisk_async_pull_mb`
(5 by default) transfer in
a background task so a slow pull never holds a build worker; `0` transfers
everything inline, and a task that fails to start falls back to inline.

A pull over plain `http` works by default and writes a warning to the Foreman
log. Set `hyperv_bootdisk_allow_http_pull` to No to refuse it. With a
thumbprint set, only an `https` pull URL is accepted, because `http` has no
certificate to check.

The image can hold tokens and network settings, so it is removed from the Hyper-V host when
the build finishes, and also when you delete the host while it is still being built. A copy
that is still running then goes on to its end first, and is removed a few minutes later. If the
Hyper-V host does not answer at that moment, the Foreman log names the file that stayed and you
must delete it yourself. The same applies when the Foreman cache was cleared after the image was
copied, or when a build runs longer than seven days: Foreman then no longer knows the file, so
look for `<host name>.iso` in the storage root or in the machine's folder.

Failure modes: a misconfigured or unreachable pull URL is refused before a
byte is staged; an aborted pull leaves its `.part` file on the host, out of
reach of the Foreman-side sweep until the next pull overwrites it; the hourly
janitor `foreman_hyperv:bootdisk_janitor` removes served ISOs, legacy JSON
receipts and `staging-*.iso.part` files older than five hours and nothing
else. New transfers no longer write the unused `staging-<nonce>.json`
receipt; the janitor still removes receipt files left by earlier versions.

Foreman 3.14 has no hook for hourly plugin jobs, so the janitor does not run by itself
there. Add a cron entry for it, for example in `/etc/cron.d/foreman_hyperv`:

```
45 * * * * foreman /usr/sbin/foreman-rake foreman_hyperv:bootdisk_janitor >/dev/null 2>&1
```

### Network boot (build) on Generation 1

Generation 1 machines PXE-boot only through a legacy network adapter, so a
`build` host keeps the legacy adapter New-VM creates. Installers without a
DEC 21140 (tulip) driver, which includes current enterprise Linux, then see
no network once PXE hands over. For those, use Generation 2, whose synthetic
adapter PXE-boots under UEFI, or provision with Boot disk, which converts the
adapter to synthetic.

### Refusals and what they mean

* `ForemanHyperv::OperationRefused` — a gate said no: a placement string
  (cluster, datastore, target computer) the hypervisor does not report; a
  cluster volume that is offline or answers no mount path; a disk whose file
  is not attributable to the machine's folder or a hypervisor-named root, or
  whose sharing state is not proven absent; a machine not powered off for an
  attach; a node whose address nothing carries; an unverifiable certificate.
* `ForemanHyperv::StrandIndeterminate` — a cluster-role write's outcome could
  not be proven by reading the role back. Nothing is rolled back and a
  `strand` row names the machine. Resolve on any cluster node with
  `Get-ClusterGroup -VMId "<instance uuid>"`: if the group is there the
  machine is healthy and cluster-owned, so give the host record that UUID
  with Build unchecked; if not, `Remove-ClusterGroup -VMId <uuid> -Force
  -RemoveResources`, then `Remove-VM`, then the machine's folder.
* `ForemanHyperv::UnsafeIdentifier` — input rejected before it reaches
  PowerShell: a wrong-shaped identifier or an attribute off the allowlist.
* Deletion guardrails — a destroy removes a disk file only when it is
  attributable and provably unshared, and the folder only when fog's folder
  proof verifies no unsafe entries remain, so a destroy can keep a folder
  while unregistering the VM.

### SCVMM management mode: asynchronous provisioning

When the compute resource runs in SCVMM management mode, machine creation is
**asynchronous**: the SCVMM server answers the create immediately and
materializes the machine's hardware — network adapters, pool-allocated MACs and
IPs — only after its clone job completes, which takes minutes for a large template. Foreman therefore defers NIC matching
and pool grants while the machine is `UnderCreation`, and a **"Wait for the
SCVMM job to finish"** task reconciles the machine's UUID, executes the deferred
grants, maps the materialized adapters onto the host's interfaces, and powers
the machine on (when power-on was requested) once the job completes. Power-on
after an SCVMM create is owned by that job wait, not by host creation.

A machine with no adapters — a template that carries no NIC — reconciles
cleanly: there is nothing to map and nothing to refuse.

**Managed PXE/DHCP builds need an explicit MAC.** `provision_method: 'build'`
hosts on a subnet with a DHCP or TFTP proxy run `setDHCP`/`setTFTP`
synchronously during host creation (priority 10), before SCVMM has
materialized a pool-allocated MAC. Name an explicit MAC address at create time
for those hosts. Image/template, unmanaged, static-IP, and boot-disk flows work
with deferred NIC matching and need no explicit MAC.

Foreman's image provisioning method is not part of this release: it stays off until its
guest OS profiles are verified against a live SCVMM server. Cloning a VM template that
you choose on the machine form is supported.

The addressing depth is bounded: MAC-grant addressing (explicit static MAC +
the pool grant coupling) is the supported depth; **address-from-pool is a
documented headless-infeasible boundary** on SCVMM 2025's PowerShell surface —
see `docs/scvmm-addressing-boundary.md` for the shapes and the operator
decision.

### Changing adapters over the API

Foreman's interface API changes the machine as well as the Foreman host:

```console
curl -u admin -H 'Content-Type: application/json' -X POST \
  -d '{"interface":{"type":"interface","managed":true,"compute_attributes":{"switch_id":"<switch id>"}}}' \
  https://foreman.example.com/api/v2/hosts/<host id>/interfaces
```

`PUT` and `DELETE` on `/api/v2/hosts/<host id>/interfaces/<interface id>` change and
remove an adapter. `PUT /api/v2/hosts/<host id>` does the same with
`interfaces_attributes`. **To add an adapter that way, send `compute_attributes` next to
it, which may be empty.** Without it, only Foreman gets the interface.

In SCVMM mode, name a `vm_network_id` instead of a `switch_id`, and a MAC address or a
`mac_address_pool_id`.

### Machine settings and show-page surfaces

* The Edit Host form carries dynamic memory (with its minimum and maximum),
  the cluster's preferred owners and virtual TPM, and in SCVMM mode the
  high-availability setting. SCVMM TPM requires Generation 2, the machine must be off to change
  the setting, and SCVMM must support the `TPMEnabled` cmdlet parameter.
* Direct cluster machines carry automatic failback: it is set once at create
  (after the cluster role add is proven) and editable afterwards — the control
  renders only where the cluster reports a role for the machine, so a
  stand-alone edit never submits a no-op.
* The VM show page lists the machine's checkpoints in both modes — the count
  rides the page's own fleet read, so a machine without checkpoints pays no
  extra shell — and removes one by its Delete button.
* Storage dropdowns label their free space, and a running machine's disk grows
  online (a shrink and a fractional gibibyte refuse).

### Console (VMConnect)

Foreman opens Hyper-V VM consoles directly from the operator's workstation to
the owning Hyper-V host over VMConnect (RDP on **TCP 2179**, or a custom port
configured in `hyperv_console_overrides`). Foreman does not proxy RDP traffic
and does not store credentials in the generated `.rdp` file.

* **Network reachability:** Operator workstations must reach TCP 2179 (or the
  configured override port) on every Hyper-V host that can run the VM. Use
  `hyperv_console_overrides` when the workstation address differs from the
  WinRM management address.
* **Foreman permissions:** `console_compute_resources_vms` authorizes the
  Compute Resource VM Console view and the REST API endpoint
  (`GET /api/v2/compute_resources/:id/available_virtual_machines/:vm_id/console`).
  `console_hosts` authorizes `/hosts/:id/console` in the Web UI.
* **Windows-side authorization:** The plugin never grants or revokes Windows
  VMConnect permissions. Operators manage access on the Windows side:
  * *Direct and Failover Cluster hosts:* `Grant-VMConnectAccess` accepts both
    individual domain users and Active Directory security groups, scopes access
    per VM, and follows clustered VMs across Failover Cluster live migration.
  * *SCVMM-managed clusters:* SCVMM's host refresher (`Read-SCVMHost`)
    overwrites ad-hoc host-level `Grant-VMConnectAccess` entries with SCVMM's
    own ACLs. Grant console access through SCVMM User Roles (Self-Service
    Owner) or `Hyper-V Administrators` instead.
* **Clients:**
  * *Windows (`mstsc.exe`):* Click **Download RDP file** and open it. Starting
    with the April 2026 Windows update, Windows displays *"Caution: Unknown
    remote connection"* for unsigned `.rdp` files; expect this prompt and
    verify the target host name before connecting (do not disable the dialog
    via registry overrides).
  * *Linux and macOS (FreeRDP 2.x / 3.x):* Run the CLI command shown on the
    console page (`xfreerdp3 /v:<host>[:<port>] /vmconnect:<vm_id> /cert:tofu`,
    using `/cert-tofu` on FreeRDP 2.x or trusting the Hyper-V host's CA
    certificate). FreeRDP 3.x does not enable VMConnect mode when opening a
    `.rdp` file alone: pass bare `/vmconnect` alongside the file
    (`xfreerdp3 <file>.rdp /vmconnect`), and use the CLI `/v:[<ipv6>]` form
    for IPv6 targets rather than opening the `.rdp` file.
* **Session behavior:** Connections run in Basic Session Mode only (clipboard,
  printers, smartcards, COM ports, WebAuthn, and drive redirection are
  disabled). Hyper-V allows one active console session per VM at a time (a
  second authorized connection disconnects the first). Stopping, destroying, or
  live-migrating a VM cleanly disconnects active sessions; reopen the console
  page after a live migration to pick up the new owning host.

### Slow links and WAN links

* `hyperv_operation_timeout` (90 s default) bounds one WinRM command;
  `hyperv_receive_timeout` (120 s) must strictly exceed it (both accept 1–3600 s).
* `hyperv_keep_session` (global, default false) keeps ONE idle WinRM session
  per Foreman process for reuse by the next request to the same endpoint —
  consecutive requests skip authentication and module import. Off (the
  default) closes every session at request end. Before enabling, check the
  hosts' shell ceiling (`winrm get winrm/config/winrs`, `MaxShellsPerUser`):
  the pool holds at most one extra idle session per process.
* A boot-disk transfer that waits for SCVMM to create the machine holds no
  Foreman worker while it waits.
* Boot-disk pulls scale their operation window with image size — a 128 KiB/s
  floor plus slack, capped at two hours — and the pull itself is a streaming,
  resumable fetch on the host side; WinRM only verifies what landed.
* Cluster listing reads run concurrently, and every fog client opened for a
  request is closed when the request completes (or, with the warm-session
  pool on, checked back in for reuse).

## Contributing

Bug reports and pull requests are welcome on GitHub at https://github.com/ananace/foreman_hyperv.

## License

The gem is available as open source under the terms of the
[GPL-3.0 License](https://www.gnu.org/licenses/gpl-3.0.html), the license this plugin's gemspec declares.
