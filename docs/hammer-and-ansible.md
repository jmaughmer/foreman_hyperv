# Hammer CLI and Ansible reference

This reference covers Direct Hyper-V and SCVMM compute resources. Replace the
example names and identifiers with values returned by Foreman or SCVMM. All
addresses and names below are examples; no lab values are required.

## Hammer: compute resources

Hammer accepts the provider as `Hyper-V` and the settings as a params file.
Use `hammer compute-resource create --help` on the installed Foreman version
for the exact parameter list.

Direct mode, WinRM over TLS with an explicitly trusted CA:

```sh
hammer compute-resource create \
  --name 'hyperv-direct' \
  --provider 'Hyper-V' \
  --params '{"url":"https://node1.example.com:5986/wsman","user":"svc-foreman@example.com","password":"CHANGE_ME","hyperv_transport":"negotiate","hyperv_ssl_verify":true,"hyperv_ca_trust_path":"/etc/pki/ca-trust/example-ca.pem"}'
```

Direct mode with Kerberos. The client keytab and `KRB5CCNAME=MEMORY:` must
already be configured for the Foreman services; see the README operator guide:

```sh
hammer compute-resource create \
  --name 'hyperv-kerberos' \
  --provider 'Hyper-V' \
  --params '{"url":"https://node1.example.com:5986/wsman","user":"svc-foreman@EXAMPLE.COM","password":"CHANGE_ME","hyperv_transport":"kerberos","hyperv_realm":"EXAMPLE.COM","hyperv_ssl_verify":true,"hyperv_ca_trust_path":"/etc/pki/ca-trust/example-ca.pem"}'
```

SCVMM mode. `hyperv_scvmm_server` may be omitted when the VMM service runs on
the host named by `url`; the port defaults to 8100:

```sh
hammer compute-resource create \
  --name 'hyperv-scvmm' \
  --provider 'Hyper-V' \
  --params '{"url":"https://vmm1.example.com:5986/wsman","user":"svc-foreman@example.com","password":"CHANGE_ME","hyperv_transport":"negotiate","hyperv_ssl_verify":true,"hyperv_ca_trust_path":"/etc/pki/ca-trust/example-ca.pem","hyperv_management_mode":"scvmm","hyperv_scvmm_server":"vmm1.example.com","hyperv_scvmm_port":8100,"hyperv_scvmm_job_timeout":1800}'
```

For a clustered Direct resource, add node-specific WinRM or console addresses
as newline-separated `NODE = host[:port]` entries:

```json
{
  "url": "https://node1.example.com:5986/wsman",
  "user": "svc-foreman@example.com",
  "password": "CHANGE_ME",
  "hyperv_ca_trust_path": "/etc/pki/ca-trust/example-ca.pem",
  "hyperv_node_overrides": "node2 = 198.51.100.12\nnode3 = node3.example.com:5986",
  "hyperv_console_overrides": "node2 = 192.0.2.22:2179"
}
```

Use that JSON with `--params @file.json` (or the equivalent Hammer params-file
syntax).

## Hammer: hosts

The compute side of a host create is `compute_attributes`. Disks and adapters
use the indexed `volumes_attributes` and `interfaces_attributes` shapes.

Direct mode: Generation 2, Secure Boot, virtual TPM, dynamic memory, automatic
start/stop and nested virtualization:

```sh
hammer host create \
  --name 'web1.example.com' \
  --organization 'Example Org' \
  --location 'Example Location' \
  --compute-resource 'hyperv-direct' \
  --compute-attributes '{"generation":2,"secure_boot_enabled":true,"tpm_enabled":true,"memory_startup":2147483648,"dynamic_memory_enabled":true,"memory_minimum":1073741824,"memory_maximum":4294967296,"automatic_start_action":"StartIfRunning","automatic_stop_action":"ShutDown","expose_virtualization_extensions":true,"interfaces_attributes":{"0":{"mac":"00:16:3E:00:00:11","compute_attributes":{"switch_id":"<switch-guid>"}}},"volumes_attributes":{"0":{"basename":"web1_disk1","size_bytes":34359738368,"disk_type":"Dynamic"}}}' \
  --interface 'type=interface,mac=00:16:3E:00:00:11'
```

A Direct boot-disk create additionally uses `provision_method=bootdisk` and,
when wanted, `bootdisk_mode=light` and `iso_upload_storage`:

```sh
hammer host create \
  --name 'web2.example.com' \
  --organization 'Example Org' \
  --location 'Example Location' \
  --compute-resource 'hyperv-direct' \
  --provision-method bootdisk \
  --compute-attributes '{"foreman_firmware":"uefi","bootdisk_mode":"light","iso_upload_storage":"C:\\ClusterStorage\\Volume1"}'
```

SCVMM mode: placement by Cloud (or Host Group), a VM Template, Guest OS
Profile, Guest Computer Name, MAC/IP pools and Storage Classification:

```sh
hammer host create \
  --name 'web3.example.com' \
  --organization 'Example Org' \
  --location 'Example Location' \
  --compute-resource 'hyperv-scvmm' \
  --compute-attributes '{"cloud_id":"<cloud-guid>","vm_template_id":"<template-guid>","guest_os_profile_id":"<guest-os-profile-guid>","guest_computer_name":"web3","storage_classification_id":"<storage-classification-guid>"}' \
  --interface 'type=interface,mac=00:16:3E:00:00:33,compute_attributes={"vm_network_id":"<vm-network-guid>","vm_subnet_id":"<vm-subnet-guid>","mac_address_pool_id":"<mac-pool-guid>","ipv4_address_type":"Static","ipv4_address_pool_id":"<ip-pool-guid>"}' \
  --volume 'name=web3_disk1,bus=0,lun=0,size=32GB,disk_type=Dynamic'
```

Hammer's repeated `--interface` and `--volume` options build the indexed
`interfaces_attributes` and `volumes_attributes` collections. When the installed
Hammer does not accept a nested `compute_attributes` value in `--interface`,
pass the complete host JSON through its params-file option instead:

```json
{
  "name": "web3.example.com",
  "compute_resource": "hyperv-scvmm",
  "compute_attributes": {
    "host_group_id": "<host-group-guid>",
    "vm_template_id": "<template-guid>",
    "guest_os_profile_id": "<guest-os-profile-guid>",
    "guest_computer_name": "web3",
    "storage_classification_id": "<storage-classification-guid>",
    "interfaces_attributes": {
      "0": {
        "mac": "00:16:3E:00:00:33",
        "compute_attributes": {
          "vm_network_id": "<vm-network-guid>",
          "vm_subnet_id": "<vm-subnet-guid>",
          "mac_address": "00:16:3E:00:00:33",
          "ipv4_address_type": "Static",
          "ipv4_address_pool_id": "<ip-pool-guid>"
        }
      }
    },
    "volumes_attributes": {
      "0": {
        "name": "web3_disk1",
        "bus": 0,
        "lun": 0,
        "size": 33554432,
        "controller_type": "SCSI",
        "disk_type": "Dynamic"
      }
    }
  }
}
```

Use explicit `mac_address` **or** `mac_address_pool_id` on an SCVMM adapter,
never both. A Static IP pool requires the VM Subnet it belongs to; the addressing
boundary is described in [SCVMM addressing](scvmm-addressing-boundary.md). A
managed PXE/DHCP build needs an explicit MAC at create time. An SCVMM create
needs one placement: Cloud, Host Group, or a named host (`vm_host`).

## Ansible: `theforeman.foreman`

Install the collection and use its compute-resource and host modules. Check
the installed collection's module arguments with
`ansible-doc theforeman.foreman.compute_resource` and
`ansible-doc theforeman.foreman.host`.

Direct resource:

```yaml
- name: Direct Hyper-V compute resource
  theforeman.foreman.compute_resource:
    server_url: https://foreman.example.com
    username: admin
    password: "{{ foreman_password }}"
    validate_certs: true
    name: hyperv-direct
    provider: Hyper-V
    params:
      url: https://node1.example.com:5986/wsman
      user: svc-foreman@example.com
      password: "{{ hyperv_password }}"
      hyperv_transport: negotiate
      hyperv_ssl_verify: true
      hyperv_ca_trust_path: /etc/pki/ca-trust/example-ca.pem
```

SCVMM resource:

```yaml
- name: SCVMM Hyper-V compute resource
  theforeman.foreman.compute_resource:
    server_url: https://foreman.example.com
    username: admin
    password: "{{ foreman_password }}"
    validate_certs: true
    name: hyperv-scvmm
    provider: Hyper-V
    params:
      url: https://vmm1.example.com:5986/wsman
      user: svc-foreman@example.com
      password: "{{ hyperv_password }}"
      hyperv_ca_trust_path: /etc/pki/ca-trust/example-ca.pem
      hyperv_management_mode: scvmm
      hyperv_scvmm_server: vmm1.example.com
      hyperv_scvmm_port: 8100
```

Direct host:

```yaml
- name: Direct Hyper-V host
  theforeman.foreman.host:
    server_url: https://foreman.example.com
    username: admin
    password: "{{ foreman_password }}"
    validate_certs: true
    name: web1.example.com
    organization: Example Org
    location: Example Location
    compute_resource: hyperv-direct
    compute_attributes:
      generation: 2
      secure_boot_enabled: true
      tpm_enabled: true
      memory_startup: 2147483648
      dynamic_memory_enabled: true
      memory_minimum: 1073741824
      memory_maximum: 4294967296
      automatic_start_action: StartIfRunning
      automatic_stop_action: ShutDown
      expose_virtualization_extensions: true
```

SCVMM host:

```yaml
- name: SCVMM Hyper-V host
  theforeman.foreman.host:
    server_url: https://foreman.example.com
    username: admin
    password: "{{ foreman_password }}"
    validate_certs: true
    name: web3.example.com
    organization: Example Org
    location: Example Location
    compute_resource: hyperv-scvmm
    compute_attributes:
      cloud_id: <cloud-guid>
      vm_template_id: <template-guid>
      guest_os_profile_id: <guest-os-profile-guid>
      guest_computer_name: web3
      storage_classification_id: <storage-classification-guid>
```

## REST inventory endpoints

Use an API token or basic auth with a user allowed to read compute resources.
The plugin-added routes are under `/api/v2/compute_resources/`; core inventory
routes may also answer under `/api/compute_resources/`.

```sh
curl -sS -u admin 'https://foreman.example.com/api/v2/compute_resources/1/available_clusters'
curl -sS -u admin 'https://foreman.example.com/api/v2/compute_resources/1/available_networks'
curl -sS -u admin 'https://foreman.example.com/api/v2/compute_resources/1/available_storage_domains'
curl -sS -u admin 'https://foreman.example.com/api/v2/compute_resources/1/available_resource_pools'
curl -sS -u admin 'https://foreman.example.com/api/v2/compute_resources/1/available_images'
curl -sS -u admin 'https://foreman.example.com/api/v2/compute_resources/1/switch_hosts'
curl -sS -u admin 'https://foreman.example.com/api/v2/compute_resources/1/scvmm_fabric'
curl -sS -u admin 'https://foreman.example.com/api/v2/compute_resources/1/available_virtual_machines/<vm-guid>/console'
```

`available_resource_pools` answers an empty list for Hyper-V. `available_images`
lists SCVMM VM templates in SCVMM mode. `switch_hosts` is Direct-mode only and
returns `null` for a node whose read did not answer. `scvmm_fabric` is
SCVMM-mode only; both refuse other modes with HTTP 422. The console endpoint
requires a running machine.
