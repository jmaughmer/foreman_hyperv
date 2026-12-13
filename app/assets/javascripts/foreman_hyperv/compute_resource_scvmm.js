// The SCVMM form's cascades: ONE fabric fetch per form render — the server's
// fingerprint-keyed cache answers it (cold 1 shell, warm 0), the page's
// server-side render and the endpoint riding the same read — and every cascade
// reads off that one answer, never fanning out per field. A failed fetch fails
// open: the server-rendered choices stand, and the save-time model gates are
// the enforcement. ES5 on purpose — the lint gate runs the repo's eslintrc,
// whose default ecmaVersion is 5.

// The fabric answer, fetched once per URL: in-flight callers queue behind the
// one request, a generation number makes the newest request own the form (the
// switch-hosts cache's shape), and a failed read is never cached — the next
// caller re-reads rather than serving a poisoned key.
var hypervScvmmFabricGen = 0;
var hypervScvmmFabricCache = null;
var hypervScvmmFabricPending = null;

function hypervScvmmFabric(url, done) {
  if (!url) { done(null); return; }
  if (hypervScvmmFabricCache && hypervScvmmFabricCache.url === url) {
    done(hypervScvmmFabricCache.info);
    return;
  }
  if (!hypervScvmmFabricPending || hypervScvmmFabricPending.url !== url) {
    hypervScvmmFabricGen += 1;
    var pending = { url: url, gen: hypervScvmmFabricGen, queue: [] };
    hypervScvmmFabricPending = pending;
    var settle = function (info) {
      var queued = pending.queue;
      pending.queue = [];
      if (pending.gen !== hypervScvmmFabricGen) {
        // A newer request took over: this answer is stale, the waiters fail open.
        queued.forEach(function (callback) { callback(null); });
        return;
      }
      if (info !== null) { hypervScvmmFabricCache = { url: url, info: info }; }
      hypervScvmmFabricPending = null;
      queued.forEach(function (callback) { callback(info); });
    };
    $.ajax({
      url: url,
      type: 'GET',
      dataType: 'json',
      success: function (data) { settle((data && data.fabric) || null); },
      error: function () { settle(null); },
    });
  }
  hypervScvmmFabricPending.queue.push(done);
}

// The row's container: the NIC/disk row, or the bare form when a control
// renders outside one.
function hypervScvmmRow(item) {
  var row = $(item).closest('.removable-item');
  return row.length ? row : $(item).closest('form');
}

// Rebuild a select's options from fabric rows through the shared DOM rebuild.
// A row that names capacity and free space (the CSVs do) rides the label;
// every other section answers the bare name. The option's VALUE stays the
// raw id — the label is display only.
function hypervScvmmFillOptions(select, rows) {
  var pairs = rows.map(function (row) {
    var value = row.id === undefined || row.id === null ? '' : String(row.id);
    var name = row.name === undefined || row.name === null ? '' : String(row.name);
    var free = row.free_space === undefined ? row.freespace : row.free_space;
    return [value, hypervFormatStorageLabel(name, free, row.capacity)];
  });
  hypervRebuildOptions(select, pairs);
}

// Show/hide + enable/disable a gated field group. Bootstrap's .hide is
// display:none !important, so the class rides with the inline style in both
// directions, and only the visible group's fields stay enabled (a hidden
// enabled field still submits its value).
function hypervScvmmToggle(group, on) {
  if (group.length === 0) { return; }
  if (on) {
    group.removeClass('hide').show();
    group.find('input, select').prop('disabled', false);
  } else {
    group.addClass('hide').hide();
    group.find('input, select').prop('disabled', true);
  }
}

function hypervScvmmFindFabric(rows, id) {
  var wanted = String(id || '').toLowerCase();
  for (var i = 0; i < rows.length; ++i) {
    if (String(rows[i].id).toLowerCase() === wanted) { return rows[i]; }
  }
  return null;
}

// The placement scope is one-or-the-other: naming one clears and dims the
// other (the create gate refuses both — the UI never submits the pair). The
// sweeps are gone: SCVMM 2025 models no cloud-to-network relation and no
// cloud-to-classification relation to sweep by, so every network and every
// classification stays selectable — the server-rendered choices stand and
// the create gate is the enforcement. A locked select is create-only and
// disabled on Edit Host: its scope stands — never clear its partner, never
// re-enable it.
function hypervScvmmPlacementScopeChange(item, kind) {
  if ($(item).data('scvmm-locked') === true) { return; }

  var form = $(item).closest('form');
  var otherName = kind === 'cloud' ? 'host_group_id' : 'cloud_id';
  var $other = form.find('select[name$="[' + otherName + ']"]');

  if (String($(item).val() || '') !== '') {
    if ($other.length) { $other.val(''); $other.prop('disabled', true); }
  } else if ($other.length && $other.data('scvmm-locked') !== true) {
    $other.prop('disabled', false);
  }
}

// VM Network → the network's subnets, the isolation badge, and the manual
// VLAN's visibility: the gate allows a manual 802.1Q only where nothing is
// isolated, and a VLAN-backed network takes its VLAN from the chosen subnet.
function hypervScvmmNetworkChange(item) {
  var row = hypervScvmmRow(item);
  var url = $(item).data('hyperv-scvmm-fabric-url');
  hypervScvmmFabric(url, function (fabric) {
    if (!fabric) { return; }
    var network = hypervScvmmFindFabric(fabric.vm_networks || [], $(item).val());
    var isolation = network ? String(network.isolation_type || '') : '';

    var badge = row.find('[data-hyperv-scvmm-isolation]');
    if (badge.length) { badge.text(isolation); }

    var networkId = String(network ? network.id : '').toLowerCase();
    hypervScvmmFillOptions(
      row.find('select[name$="[vm_subnet_id]"]'),
      (fabric.vm_subnets || []).filter(function (subnet) {
        return String(subnet.vm_network_id).toLowerCase() === networkId;
      })
    );

    var vlan = row.find('input[name$="[vlan_id]"]');
    if (vlan.length) {
      if (isolation === 'NoIsolation') {
        vlan.prop('disabled', false);
      } else {
        vlan.prop('disabled', true).val('');
      }
    }

    // The subnet list just changed under the row: refresh the IP pools for
    // the selection the new list offers, so the pools never lag the subnet.
    var subnetSelect = row.find('select[name$="[vm_subnet_id]"]');
    if (subnetSelect.length) { hypervScvmmSubnetChange(subnetSelect[0]); }
  });
}

// VM Subnet → the Static IP pools of that subnet, per family. A pool whose
// family the fabric did not answer rides BOTH selects — the fail-open
// posture the save-time family gate enforces (a wrong family refuses there).
function hypervScvmmSubnetChange(item) {
  var row = hypervScvmmRow(item);
  var url = $(item).data('hyperv-scvmm-fabric-url');
  hypervScvmmFabric(url, function (fabric) {
    if (!fabric) { return; }
    var subnet = hypervScvmmFindFabric(fabric.vm_subnets || [], $(item).val());
    var subnetId = String(subnet ? subnet.id : '').toLowerCase();
    var pools = (fabric.ip_pools || []).filter(function (pool) {
      return String(pool.vm_subnet_id).toLowerCase() === subnetId;
    });
    hypervScvmmFillOptions(
      row.find('select[name$="[ipv4_address_pool_id]"]'),
      pools.filter(function (pool) { return pool.is_ipv6 !== true; })
    );
    hypervScvmmFillOptions(
      row.find('select[name$="[ipv6_address_pool_id]"]'),
      pools.filter(function (pool) { return pool.is_ipv6 !== false; })
    );
  });
}

// Logical Switch → the port classifications attached to it. With no switch
// named every classification stands (the gate checks attachment only against
// a named switch).
function hypervScvmmSwitchChange(item) {
  var row = hypervScvmmRow(item);
  var url = $(item).data('hyperv-scvmm-fabric-url');
  hypervScvmmFabric(url, function (fabric) {
    if (!fabric) { return; }
    var switchRow = hypervScvmmFindFabric(fabric.logical_switches || [], $(item).val());
    var classifications = fabric.port_classifications || [];
    if (switchRow) {
      // The GUIDs are case-insensitive on the wire and the form answers both
      // casings — compare lowercased on both sides.
      var attached = (switchRow.port_classification_ids || []).map(function (id) {
        return String(id).toLowerCase();
      });
      classifications = classifications.filter(function (row) {
        return attached.indexOf(String(row.id).toLowerCase()) !== -1;
      });
    }
    hypervScvmmFillOptions(row.find('select[name$="[port_classification_id]"]'), classifications);
  });
}

// The address families: the type select drives its group — dynamic disables
// the static answers, so the payload never contradicts the type. Every SCVMM
// MAC is static, so the MAC group carries no type select at all.
function hypervScvmmAddressTypeChange(item, family) {
  var row = hypervScvmmRow(item);
  hypervScvmmToggle(row.find('[data-hyperv-scvmm-' + family + '-static]'), $(item).val() === 'Static');
}

// The selects never fire onload: the first-load pass runs every cascade that
// has a preselected value to cascade from, so an edit form renders
// consistently before anyone touches it. The fetch cascades stay silent
// where their select is empty — nothing to cascade, and the
// server-rendered choices stand instead of being wiped by an empty pass.
// The one fabric fetch serves every cascade that fires — in-flight callers
// queue behind it.
$(document).ready(function () {
  $('select[name$="[cloud_id]"], select[name$="[host_group_id]"]').each(function () {
    var kind = String($(this).attr('name')).indexOf('host_group_id') !== -1 ? 'host_group' : 'cloud';
    hypervScvmmPlacementScopeChange(this, kind);
  });
  $('select[name$="[vm_network_id]"]').each(function () {
    if (String($(this).val() || '') !== '') { hypervScvmmNetworkChange(this); }
  });
  $('select[name$="[vm_subnet_id]"]').each(function () {
    if (String($(this).val() || '') !== '') { hypervScvmmSubnetChange(this); }
  });
  $('select[name$="[logical_switch_id]"]').each(function () {
    if (String($(this).val() || '') !== '') { hypervScvmmSwitchChange(this); }
  });
  $('select[name$="[ipv4_address_type]"]').each(function () { hypervScvmmAddressTypeChange(this, 'ipv4'); });
  $('select[name$="[ipv6_address_type]"]').each(function () { hypervScvmmAddressTypeChange(this, 'ipv6'); });
});
