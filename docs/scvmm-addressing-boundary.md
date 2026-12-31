# SCVMM addressing — supported depth and boundaries

Operator-facing record of what the SCVMM management mode can and cannot do
with MAC and IP addressing.

## Supported addressing depth

- **Explicit static MAC** — a create that carries a MAC materializes its
  adapter with it, the post-create static-MAC grant passes, and the machine
  reaches Running with its NIC reconciled onto the host's interfaces. Managed
  PXE/DHCP builds need exactly this: the build's DHCP/TFTP writes run before
  the clone job materializes a pool-allocated MAC, so name the MAC at create.
- **Automatic MAC assignment** — a create without a MAC lets SCVMM allocate
  one from the VM network's address pools; the allocation is read back and
  synchronized onto the host's interfaces before the machine powers on.
- **MAC pool grant** — the grant targets the already-created adapter (the
  post-create coupling), and the plugin's grant path rides it.
- **IP grants and revokes** — the IP grant names the adapter by the generic
  grant surface (static-IP pool + adapter object, Foreman's own address
  riding first), and a revoke resolves the allocation by address and returns
  it to the pool. Create-time NIC children carry no pool parameter: pools ride
  the post-create grants, never a create parameter.

## The boundary: address-from-pool is not reachable headlessly

Address-from-pool — a static-IP pool assigning the NIC's address — requires
the NIC to name a **VM Subnet** the pool belongs to. On the SCVMM 2025
PowerShell surface:

- `New-SCVMSubnet` creation was refused for a no-isolation VM network across
  every shape tried — bare, VLAN-less, an alternate range, after removing the
  suspected anchors, and via a freshly created logical-network definition.
- SCVMM's subnet space is **global**: an existing claim blocks a new subnet
  over an overlapping range.
- Every `New-SCStaticIPAddressPool` parameter set is **anchored** (logical
  network definition, VM Subnet, or multicast switch) — an unanchored pool
  creation does not bind.

With no VM Subnet creatable headlessly, the pool's subnet tie is unreachable
and the address-from-pool gate cannot be satisfied. **Characterization**: a
real SCVMM 2025 limitation — at least on the headless PowerShell surface —
and partly environment-specific (an address space already carrying a global
claim blocks the subnet seed; a fresh fabric might allow it — unverified).

## Operator options

1. The console/SDN wizard path — a wider surface than PowerShell (unverified).
2. A VLAN-network re-design — a different isolation type.
3. **Accept the MAC-grant depth** (the decision this record carries) — the
   create path is fully proven to Running with its NIC; addressing stays at
   explicit/dynamic MAC.

## Cross-references

- README.md — "SCVMM management mode: asynchronous provisioning" and
  "Refusals and what they mean".