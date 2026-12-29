# frozen_string_literal: true

# WinRM shell-count budgets — Rails assert_queries-style wire budget
# helper. Performance regressions shipped silently because tests asserted
# correctness but never wire call counts (ListingPipeline's ~45 s standalone
# vms, destroy_vm's 1 + 2D uncached Get-ClusterSharedVolume reads, Server#security
# opening 4 shells, the 150–180 RTT New Host form).
#
# A client counted by this helper must record shell/run_cmd/run_wql calls —
# wrap the transport spy in tests so client.recorded_shells / recorded_wql
# exist (Fog.mock! spies or the OfflineClient/RecordingClient doubles, promoted
# to test/support so they stop being copy-pasted per test file).
module WinRmBudgetHelper
  def assert_max_winrm_calls(client, max_shells:, max_wql: 2)
    before_shells = client.recorded_shells.size
    before_wql = client.recorded_wql.size
    result = yield
    used_shells = client.recorded_shells.size - before_shells
    used_wql = client.recorded_wql.size - before_wql
    assert_operator used_shells, :<=, max_shells,
                    "WinRM shell budget exceeded: #{used_shells} > #{max_shells}"
    assert_operator used_wql, :<=, max_wql,
                    "WQL budget exceeded: #{used_wql} > #{max_wql}"
    result
  end

  # Frozen ceilings — widen only with a WAN budget note in the plan:
  #   standalone vms                    <= 1 shell
  #   available_storage_domains (warm)   = 0 shells
  #   DvdDrive#update                    = 1 shell
  #   Vhd#destroy                        = 1 shell, O(1) CSV reads (not O(disks))
  #   Server#tpm_enabled=               <= 2 shells
  #   destroy_vm cluster reads           constant (no 1 + 2D pattern)
  BUDGETS = {
    vms_standalone: { max_shells: 1 },
    available_storage_domains_warm: { max_shells: 0 },
    dvd_drive_update: { max_shells: 1 },
    vhd_destroy: { max_shells: 1 },
    tpm_enabled_write: { max_shells: 2 },
    # The unbatched UEFI TPM read's accepted cost (one vm_compute_attributes
    # call): the firmware and security seams pay one shell each on a cold
    # instance; a BIOS machine pays neither (fog's security answers nil
    # before any wire). Core calls vm_compute_attributes once per
    # host-update request, and the plugin reads the TPM seam exactly once
    # per call (pinned in the owners-write suite) — the per-call count is
    # the contract a future multiplication shows up against.
    vm_compute_attributes_uefi: { max_shells: 2, max_wql: 0 },
    # Two adapters with a new VLAN, three grown disks and one setting, after the machine is read.
    direct_save_adapters_and_disks: { max_shells: 14, max_wql: 0 },
    # The SCVMM pages. A browser request has 60 seconds in all, and one SCVMM
    # call can take 20 of them, so a new call here needs a lab measurement.
    scvmm_new_host_cold: { max_shells: 1, max_wql: 0 },
    scvmm_new_host_warm: { max_shells: 0, max_wql: 0 },
    scvmm_edit_host_cold: { max_shells: 3, max_wql: 0 },
    scvmm_edit_host_warm: { max_shells: 2, max_wql: 0 },
    scvmm_save_every_kind: { max_shells: 6, max_wql: 0 }
  }.freeze
end
