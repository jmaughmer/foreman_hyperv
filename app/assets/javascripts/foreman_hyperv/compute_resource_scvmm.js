// The SCVMM form. One fabric fetch serves every select; when it fails, the server-rendered
// options stay and the save checks them.

// The fabric answer, fetched once per URL: in-flight callers queue behind the
// one request, a generation number makes the newest request own the form (the
// switch-hosts cache's shape), and a failed read is never cached — the next
// caller re-reads rather than serving a poisoned key.
var hypervScvmmFabricGen = 0;
var hypervScvmmFabricCache = null;
var hypervScvmmFabricPending = null;

function hypervScvmmFabric(url, done) {
  if (!url) { done(null); return; }
  url = hypervScvmmFabricUrl(url);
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

function hypervScvmmFabricUrl(url) {
  return url + (url.indexOf('?') === -1 ? '?' : '&') + 'sections=vm_networks,vm_subnets,ip_pools';
}

// The row's container: the NIC/disk row, or the bare form when a control
// renders outside one.
function hypervScvmmRow(item) {
  var row = $(item).closest('.removable-item');
  return row.length ? row : $(item).closest('form');
}

function hypervScvmmFillOptions(select, rows) {
  var pairs = rows.map(function (row) {
    var value = row.id === undefined || row.id === null ? '' : String(row.id);
    var name = row.name === undefined || row.name === null ? '' : String(row.name);
    return [value, name];
  });
  hypervRebuildOptions(select, pairs);
}

// Show or hide a group of fields. Hidden fields are disabled, or the browser would submit them.
// Bootstrap's .hide is !important, so show() alone is not enough.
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

// A machine is placed in a cloud or in a host group: choosing one clears and disables the other.
// Networks and classifications are not filtered, because SCVMM has no relation to filter by. A
// locked select (Edit Host) is never changed.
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

// A template clone already owns SCSI bus 0 LUN 0, and SCVMM rejects
// -StorageClassification on new blank disks during a template create.
function hypervScvmmTemplateChange(item) {
  if ($(item).data('scvmm-locked') === true) { return; }

  var form = $(item).closest('form');
  var value = String($(item).val() || '');
  var raw = item.getAttribute('data-template-meta') || '{}';
  if (item._hypervTemplateMetaRaw !== raw) {
    try {
      item._hypervTemplateMeta = JSON.parse(raw) || {};
    } catch (e) {
      item._hypervTemplateMeta = {};
    }
    item._hypervTemplateMetaRaw = raw;
  }
  var meta = item._hypervTemplateMeta || {};
  var hint = form.find('#hyperv_scvmm_template_hint');
  var template = meta[value];
  if (hint.length) {
    if (template && (template.nic_count > 0 || template.disk_count > 0)) {
      var t = typeof __ === 'function' ? __ : function (text) { return text; };
      hint[0].textContent = t('Template inherits %{nics} network adapter(s) and %{disks} disk(s).')
        .replace('%{nics}', template.nic_count)
        .replace('%{disks}', template.disk_count);
      hint.removeClass('hide');
    } else {
      hint.addClass('hide');
      hint[0].textContent = '';
    }
  }

  var hasTemplate = value !== '';
  var $classification = form.find('select[name$="[storage_classification_id]"]');
  if ($classification.length && $classification.data('scvmm-locked') !== true) {
    if (hasTemplate) {
      $classification.val('');
      $classification.prop('disabled', true);
    } else {
      $classification.prop('disabled', false);
    }
  }
  if (!hasTemplate) { return; }

  form.find('#storage_volumes .removable-item').each(function () {
    if ($(this).closest('.volumes_fields_template').length) { return; }
    var $bus = $(this).find('input[name$="[bus]"]');
    var $lun = $(this).find('input[name$="[lun]"]');
    if ($bus.length && $lun.length && !$lun.prop('disabled') &&
        String($bus.val() || '') === '0' && String($lun.val() || '') === '0') {
      $lun.val('2');
    }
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
    var matchingSubnets = (fabric.vm_subnets || []).filter(function (subnet) {
      return String(subnet.vm_network_id).toLowerCase() === networkId;
    }).sort(function (a, b) {
      return String(a.name || '').toLowerCase().localeCompare(String(b.name || '').toLowerCase());
    });
    hypervScvmmFillOptions(row.find('select[name$="[vm_subnet_id]"]'), matchingSubnets);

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

// VM Subnet → the Static IP pools of that subnet, per family. A pool of an unknown family is in
// both lists; the save refuses a wrong one.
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

// The address families: the type select drives its group — dynamic disables
// the static answers, so the payload never contradicts the type. Every SCVMM
// MAC is static, so the MAC group carries no type select at all.
function hypervScvmmAddressTypeChange(item, family) {
  var row = hypervScvmmRow(item);
  hypervScvmmToggle(row.find('[data-hyperv-scvmm-' + family + '-static]'), $(item).val() === 'Static');
}

// Selects do not fire onload: update every select that depends on a preselected value. An empty
// select changes nothing.
$(document).ready(function () {
  $('select[name$="[cloud_id]"], select[name$="[host_group_id]"]').each(function () {
    var kind = String($(this).attr('name')).indexOf('host_group_id') !== -1 ? 'host_group' : 'cloud';
    hypervScvmmPlacementScopeChange(this, kind);
  });
  $('select[name$="[vm_template_id]"]').each(function () {
    if (String($(this).val() || '') !== '') { hypervScvmmTemplateChange(this); }
  });
  $('select[name$="[vm_network_id]"]').each(function () {
    if (String($(this).val() || '') !== '') { hypervScvmmNetworkChange(this); }
  });
  $('select[name$="[vm_subnet_id]"]').each(function () {
    var network = $(this).closest('.removable-item').find('select[name$="[vm_network_id]"]');
    if (network.length && String(network.val() || '') !== '') { return; }
    if (String($(this).val() || '') !== '') { hypervScvmmSubnetChange(this); }
  });
  $('select[name$="[ipv4_address_type]"]').each(function () { hypervScvmmAddressTypeChange(this, 'ipv4'); });
  $('select[name$="[ipv6_address_type]"]').each(function () { hypervScvmmAddressTypeChange(this, 'ipv6'); });
});
