## v0.3.0 2026-12-30

### Upgrade notes

- Foreman 3.14 or newer and `fog-hyperv` 0.3 are required.
- The certificate of an `https` endpoint is now checked. Before the upgrade, make
  sure that the Foreman host trusts it. Otherwise set `hyperv_ca_trust_path`, or turn
  off `hyperv_ssl_verify`, on the compute resource right after the upgrade.
- A new machine gets the short host name, for example `web1`. Set
  `hyperv_vm_name_style` to `fqdn` to keep the domain in the name. Existing machines
  keep their names.
- Existing compute resources stay in direct mode.

### Added

- SCVMM mode: create, edit, power and delete machines through an SCVMM server, with
  placement in clouds, host groups and hosts, and clones of VM templates. Foreman
  follows a create in a task.
- Failover clusters: machines on every node, placement on shared volumes, preferred
  owners and automatic failback.
- Boot disk provisioning for networks without PXE or DHCP. The Hyper-V host downloads
  the image itself, can resume the download, and checks it.
- Console through VMConnect, in the web UI and the API, with an RDP file and a
  FreeRDP command. `hyperv_console_overrides` sets other addresses or ports.
- Checkpoints on the machine page, with a button to delete one.
- Virtual TPM and high availability settings in SCVMM mode.
- Kerberos and client certificate logon, and settings for the CA, the timeouts and the
  cache lifetime of a compute resource.
- `hyperv_node_overrides`, for cluster nodes that Foreman reaches at another address.
- Free space in the storage lists, and a placement path for a new machine.
- Foreman's interface API changes the machine as well: it adds, changes and removes
  network adapters.
- API answers for the networks and clusters of a compute resource, the switches of each
  host, and the SCVMM fabric.
- `hyperv_keep_session`, off by default, keeps a WinRM session open between requests.
- Support for Foreman 5.0, and a template for translations.

### Changed

- Every network adapter has a static MAC address that is the same in Foreman and in
  Hyper-V. It is chosen before the machine is created, so a new machine is no longer
  started to get one.
- Existing machines are found on whichever cluster node has them now.
- A host is not deleted while a cluster node that could still have its machine does not
  answer.
- Invalid machine settings are refused before the machine is changed. This covers
  identifiers, names, dynamic memory limits, VLAN IDs, and making a disk smaller.
- The form offers only the switches that the chosen host has.
- The Hosts page reads the power state of all machines on a node at once.

### Fixed

- Start a new machine when "Power ON this machine" is set. It always stayed off.
- Choose the generation of a machine from its firmware, and do not offer UEFI for a
  BIOS machine.
- Write a MAC address that is entered in Foreman to the network adapter.
- Make reset, power cycle and forced power off work, and let a soft reboot shut down
  the operating system first.
- Show Hyper-V compute resources in the API. The request failed.
- Report an error when a compute resource cannot be reached, instead of saving it
  without a word.
- Show machines that have no network adapter.
- Link a new interface to the adapter on its own switch, and not to one without a
  switch.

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