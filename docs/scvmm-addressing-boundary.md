# SCVMM addressing boundary — MAC-grant depth (the D7 IP-first / address-from-pool line)

Operator-facing boundary record for the SCVMM management mode (2026-12-11 —
operator decision: **ACCEPT the MAC-grant depth**; the D7 IP-first /
address-from-pool proof is documented as a headless-infeasible boundary and
not pursued via console/VLAN at this time).

## What is live-proven (the supported addressing depth)

- **Explicit static MAC** — a NIC-bearing create carries the MAC, the adapter
  materializes with the clone, the post-create Set-Static-MAC grant passes,
  and the machine reaches Running with its NIC reconciled onto the host's
  interfaces (the phase-7.3 live ride).
- **MAC pool grant** — `Grant-SCMACAddress` targets the ALREADY-CREATED
  adapter (the post-create coupling); the measured live surface confirms the
  parameter shape, and the plugin's grant path is wired to it.
- **Pool-family logic** — unit-proven and wire-fixed against the measured
  SCVMM 2025 surface (fog `89dba06` + plugin `07d9f6a`): the IP grant names
  the adapter by the generic grant surface (`Grant-SCIPAddress` with
  `StaticIPAddressPool` + `GrantToObjectType VirtualNetworkAdapter` +
  `GrantToObjectID`, Foreman-IP-first unchanged), the revoke resolves the
  allocation by address (`Revoke-SCIPAddress` with `AllocatedIPAddress` +
  `ReturnToPool`), and the create-time NIC child carries NO pool parameter
  (the measured JobGroup set has none — the pools ride the post-create
  grants, never a create parameter).

## What is blocked, and why (an honest limitation)

**Address-from-pool** — a Static-IP pool assigning the NIC's address (the D7
Foreman-IP-first grant) — requires the NIC to name a **VM Subnet** the pool
belongs to (the plugin's gate-6 contract). On the measured SCVMM 2025
PowerShell surface:

- `New-SCVMSubnet` creation was refused for the lab's NoIsolation VM network
  across every measured shape — bare, VLAN-less `SubnetVLan`, an alternate
  range, after removing the suspected anchors, and via a freshly created
  `LogicalNetworkDefinition` — the same network-targeted refusal each time.
- SCVMM's subnet space is **global**: an existing claim blocks a new subnet
  over an overlapping range (the lab's address space was already claimed by a
  legacy logical network definition).
- Every `New-SCStaticIPAddressPool` parameter set is **anchored**
  (`ByLogicalNetworkDefinition`, `ByVMSubnet`, `ByMulticastSwitch`) — an
  unanchored pool creation does not bind.

With no VM subnet creatable headlessly, the pool's `VMSubnet` tie is
unreachable and gate 6 cannot be satisfied. **Characterization**: a real
SCVMM 2025 limitation — at least on the headless PowerShell surface — and
partly lab-specific (the lab's address space carries a pre-existing global
claim; a fresh fabric might allow the subnet seed — unverified).

## Operator options (decided 2026-12-11: option 3)

1. The console/SDN wizard path — a wider surface than PowerShell (unverified).
2. A VLAN-network re-design — a different isolation type.
3. **Accept the MAC-grant depth** (chosen) — the create path is fully proven
   to Running with its NIC; addressing stays at explicit/dynamic MAC.

## Cross-references

- This README — "SCVMM management mode: asynchronous provisioning" +
  "Refusals and what they mean".
- Lab evidence: `../hyperv-sandbox/docs/evidence/scvmm-phase-7/phase-7.2b-gem-fix/`
  — 25 (the fabric execution round + the seed measurements) and 26 (the 7.3
  closure record).
