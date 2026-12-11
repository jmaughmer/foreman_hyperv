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

// Rebuild a select's options from fabric rows, keeping the current selection
// only while the new list still offers it (the storage-domains sweep's shape).
function hypervScvmmFillOptions(select, rows) {
  if (select.length === 0) { return; }
  var current = select.val() || '';
  var html = '<option value=""></option>';
  var offered = [];
  rows.forEach(function (row) {
    var value = row.id === undefined || row.id === null ? '' : String(row.id);
    var text = row.name === undefined || row.name === null ? '' : String(row.name);
    offered.push(value);
    html += '<option value="' + hypervScvmmEscape(value) + '">' + hypervScvmmEscape(text) + '</option>';
  });
  select.html(html);
  select.val(offered.indexOf(current) !== -1 ? current : '');
}

function hypervScvmmEscape(text) {
  return text.replace(/&/g, '&amp;').replace(/</g, '&lt;')
    .replace(/>/g, '&gt;').replace(/"/g, '&quot;');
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
  var found = null;
  rows.forEach(function (row) {
    if (String(row.id).toLowerCase() === wanted) { found = row; }
  });
  return found;
}

// The placement scope is one-or-the-other: naming one clears and dims the
// other (the create gate refuses both — the UI never submits the pair). A
// cloud sweeps the storage classifications it names; the VM networks stay
// whole — SCVMM 2025 models no cloud-to-network relation to sweep by.
function hypervScvmmPlacementScopeChange(item, kind) {
  var form = $(item).closest('form');
  var otherName = kind === 'cloud' ? 'host_group_id' : 'cloud_id';
  var $other = form.find('select[name$="[' + otherName + ']"]');

  if (String($(item).val() || '') !== '') {
    if ($other.length) { $other.val(''); $other.prop('disabled', true); }
  } else if ($other.length) {
    $other.prop('disabled', false);
  }

  if (kind !== 'cloud') { return; }
  var url = $(item).data('hyperv-scvmm-fabric-url');
  hypervScvmmFabric(url, function (fabric) {
    if (!fabric) { return; } // fail open: the server-rendered choices stand
    var cloud = hypervScvmmFindFabric(fabric.clouds || [], $(item).val());
    var networks = form.find('select[name$="[vm_network_id]"]');
    var classifications = form.find('select[name$="[storage_classification_id]"]');
    // SCVMM 2025 models no cloud<->VM-network relation (vm_network_ids is null),
    // so every fabric VM network stays selectable regardless of cloud scope.
    hypervScvmmFillOptions(networks, fabric.vm_networks || []);
    if (!cloud || !cloud.storage_classification_ids) {
      hypervScvmmFillOptions(classifications, fabric.storage_classifications || []);
      return;
    }
    var storageIds = (cloud.storage_classification_ids || []).map(String);
    hypervScvmmFillOptions(classifications, (fabric.storage_classifications || []).filter(function (row) {
      return storageIds.indexOf(String(row.id)) !== -1;
    }));
  });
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
  });
}

// VM Subnet → the Static IP pools of that subnet, per family (a pool whose
// family the fabric did not answer degrades to allowed — the gate's posture).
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
      pools.filter(function (pool) { return pool.is_ipv6 === true; })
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
      var attached = (switchRow.port_classification_ids || []).map(String);
      classifications = classifications.filter(function (row) {
        return attached.indexOf(String(row.id)) !== -1;
      });
    }
    hypervScvmmFillOptions(row.find('select[name$="[port_classification_id]"]'), classifications);
  });
}

// MAC allocation and the address families: the type select drives its group —
// dynamic disables the static answers, so the payload never contradicts the
// type (an explicit MAC and a MAC pool are mutually exclusive at the gate).
function hypervScvmmMacTypeChange(item) {
  var row = hypervScvmmRow(item);
  hypervScvmmToggle(row.find('[data-hyperv-scvmm-mac-static]'), $(item).val() === 'Static');
}

function hypervScvmmAddressTypeChange(item, family) {
  var row = hypervScvmmRow(item);
  hypervScvmmToggle(row.find('[data-hyperv-scvmm-' + family + '-static]'), $(item).val() === 'Static');
}

// The selects never fire onload: the first-load pass runs every cascade from
// the server-rendered selections, so an edit form renders consistently before
// anyone touches it. The one fabric fetch serves them all — in-flight callers
// queue behind it.
$(document).ready(function () {
  $('select[name$="[cloud_id]"], select[name$="[host_group_id]"]').each(function () {
    var kind = String($(this).attr('name')).indexOf('host_group_id') !== -1 ? 'host_group' : 'cloud';
    hypervScvmmPlacementScopeChange(this, kind);
  });
  $('select[name$="[vm_network_id]"]').each(function () { hypervScvmmNetworkChange(this); });
  $('select[name$="[vm_subnet_id]"]').each(function () { hypervScvmmSubnetChange(this); });
  $('select[name$="[logical_switch_id]"]').each(function () { hypervScvmmSwitchChange(this); });
  $('select[name$="[mac_address_type]"]').each(function () { hypervScvmmMacTypeChange(this); });
  $('select[name$="[ipv4_address_type]"]').each(function () { hypervScvmmAddressTypeChange(this, 'ipv4'); });
  $('select[name$="[ipv6_address_type]"]').each(function () { hypervScvmmAddressTypeChange(this, 'ipv6'); });
});
