// <select> never fires an onload event, so the first-load pass these selects
// need (storage domains for the named cluster, switch dimming for the named
// host) is made here instead of an inline attribute. The handlers are the
// onchange handlers themselves: one fetch, one apply, and every answer they
// can give is fail-open — an empty selection or a failed fetch leaves the
// server-rendered choices standing.
$(document).ready(function () {
  $('#host_compute_attributes_cluster_name, #compute_attribute_vm_attrs_cluster_name')
    .each(function () { hypervClusterChange(this); });
  $('#host_compute_attributes_computer_name, #compute_attribute_vm_attrs_computer_name')
    .each(function () { hypervHostChange(this); });
});

function hypervDynamicMemoryChange(item) {
  var toIter = [
    '#host_compute_attributes_memory_maximum',
    '#host_compute_attributes_memory_minimum',
    '#compute_attribute_vm_attrs_memory_maximum',
    '#compute_attribute_vm_attrs_memory_minimum',
  ];

  if (item.checked) {
    for (var i = 0; i < toIter.length; ++i) {
      $(toIter[i]).removeAttr('disabled');
    }
  } else {
    for (var i = 0; i < toIter.length; ++i) {
      $(toIter[i]).attr('disabled', true);
    }
  }
}

function hypervHostChange(item) {
  console.log('Hyper-V host changed to ' + $(item).val());

  $('table.hyperv-host-info').hide();
  $('table.hyperv-host-info[data-host="'+$(item).val()+'"]').show();

  // PLG-59: which switches this node answers is a per-node fact the union
  // dropdown cannot carry, so the form asks the endpoint for the map and dims
  // what the chosen node is PROVEN to lack. Fail-open everywhere: an unknown
  // node, a failed fetch, a GUID the endpoint list does not carry — all leave
  // every option standing, with one line saying the node could not be
  // confirmed. The save-time gate in the model is the enforcement; this is
  // the early word.
  hypervFilterSwitchesForHost(item);
}

// The map is fetched once and reused while its key holds. The key is the
// resource plus the cluster the form currently names, because the map is a
// statement about that cluster's nodes; changing the cluster and then the
// host re-fetches. Requests carry a generation number: when a newer fetch
// has been asked for, an older in-flight response no longer speaks for the
// form and applies no dim (last REQUEST wins, not last RESPONSE).
var hypervSwitchHostsGen = 0;
function hypervSwitchHosts(hostSelect, done) {
  var url = $(hostSelect).data('hyperv-switch-hosts-url');
  if (!url) { done(null); return; }

  var $cluster = $(hostSelect).closest('form').find('select[name$="cluster_name]"]').first();
  var cluster = $cluster.length ? ($cluster.val() || '') : '';
  var key = url + '|' + cluster;

  if (window.hypervSwitchHostsCache && window.hypervSwitchHostsCache.key === key) {
    done(window.hypervSwitchHostsCache.info);
    return;
  }

  hypervSwitchHostsGen += 1;
  var gen = hypervSwitchHostsGen;
  $.ajax({
    url: url + (cluster ? '?cluster_name=' + encodeURIComponent(cluster) : ''),
    type: 'GET',
    dataType: 'json',
    success: function (data) {
      if (gen !== hypervSwitchHostsGen) { return; }
      var cr = (data && data.compute_resource) || {};
      window.hypervSwitchHostsCache = { key: key, info: { switchHosts: cr.switch_hosts || {}, endpointSwitches: cr.endpoint_switches || null } };
      done(window.hypervSwitchHostsCache.info);
    },
    error: function () {
      // Silence is not absence: the map is simply not held, and the caller
      // fails open. Nothing is cached for a failed read.
      if (gen !== hypervSwitchHostsGen) { return; }
      done(null);
    },
  });
}

function hypervFilterSwitchesForHost(hostSelect) {
  var $form = $(hostSelect).closest('form');
  var switchSelects = $form.find('select[name$="switch_id]"]');
  if (switchSelects.length === 0) { return; }

  var clear = function (note) {
    switchSelects.each(function () {
      var $select = $(this);
      $select.find('option').prop('disabled', false);
      $select.next('span.hyperv-switch-hosts-note').remove();
      if (note) {
        $select.after('<span class="hyperv-switch-hosts-note help-block">' + note + '</span>');
      }
    });
  };

  if (!$(hostSelect).data('hyperv-switch-hosts-url')) {
    // No endpoint wired (a resource the plugin did not render the hook for):
    // nothing to say.
    clear(null);
    return;
  }

  var note = __('Hyper-V switches at this node could not be confirmed.');

  hypervSwitchHosts(hostSelect, function (info) {
    var host = $(hostSelect).val();
    if (!info || !host) { clear(note); return; }

    var present = null;
    Object.keys(info.switchHosts).forEach(function (name) {
      if (String(name).toLowerCase() === String(host).toLowerCase()) {
        present = info.switchHosts[name];
      }
    });
    if (!Array.isArray(present)) { clear(note); return; }

    var presentLower = present.map(function (name) { return String(name).toLowerCase(); });
    var guidToName = {};
    if (Array.isArray(info.endpointSwitches)) {
      info.endpointSwitches.forEach(function (sw) { guidToName[String(sw.id)] = sw.name; });
    }

    clear(null);
    switchSelects.each(function () {
      $(this).find('option').each(function () {
        var guid = String($(this).attr('value') || '');
        var name = guidToName[guid];
        // A blank option, or a GUID the endpoint's own list no longer holds,
        // stays exactly where it was: only a name the node is proven to lack
        // gets dimmed.
        if (name === undefined) { return; }
        $(this).prop('disabled', presentLower.indexOf(String(name).toLowerCase()) === -1);
      });
    });
  });
}

function hypervVLANModeChange(item) {
  var parent = [...document.querySelectorAll('fieldset.compute_attributes')].filter(el => el.contains(item))[0];
  if (parent == undefined) {
    parent = [...document.querySelectorAll('div.fields')].filter(el => el.contains(item))[0];
  }

  $(parent.querySelectorAll('[data-hyperv-vlan-mode]')).hide();
  $(parent.querySelectorAll('[data-hyperv-vlan-mode] input')).attr('disabled', true);
  $(parent.querySelectorAll('[data-hyperv-vlan-mode] select')).attr('disabled', true);

  var id = '[data-hyperv-vlan-mode="' + $(item).val().toLowerCase() + '"]';
  $(parent.querySelectorAll(id)).show();
  $(parent.querySelectorAll(id + ' input')).removeAttr('disabled');
  $(parent.querySelectorAll(id + ' select')).removeAttr('disabled');
}

function hypervVLANPrivateModeChange(item) {
  var parent = [...document.querySelectorAll('fieldset.compute_attributes')].filter(el => el.contains(item))[0];
  if (parent == undefined) {
    parent = [...document.querySelectorAll('div.fields')].filter(el => el.contains(item))[0];
  }

  $(parent.querySelectorAll('[data-hyperv-vlan-private-mode]')).hide();
  $(parent.querySelectorAll('[data-hyperv-vlan-private-mode] input')).attr('disabled', true);

  if ($(item).val() == 'Promiscuous') {
    var id = '[data-hyperv-vlan-private-mode="plural"]';
  } else {
    var id = '[data-hyperv-vlan-private-mode="singular"]';
  }
  $(parent.querySelectorAll(id)).show();
  $(parent.querySelectorAll(id + ' input')).removeAttr('disabled');
}

// PLG-60: shared volumes are a per-cluster fact and the volume partial was
// rendered against the endpoint's own cluster. Changing the cluster refills
// every datastore select in the form — the hidden "Add Volume" template
// included, so volumes added after a cluster change are born with the right
// choices too. A failed fetch leaves every option exactly as the server
// rendered it (the save-time membership check is the enforcement); a cluster
// that offers nothing leaves only the blank, which is the honest
// "no instruction". A selection survives a refill only while the new list
// still offers it; a name no longer offered resets to the blank rather than
// keeping a choice the list denies.
var hypervClusterChangeGen = 0;
function hypervClusterChange(item) {
  var url = $(item).data('hyperv-storage-domains-base-url');
  if (!url) { return; }

  var $form = $(item).closest('form');
  var selects = $form.find('select[name$="[datastore]"]');
  if (selects.length === 0) { return; }

  var cluster = $(item).val() || '';
  if (cluster === '') {
    // No cluster named: nothing to place on, and nothing to name.
    hypervClusterChangeGen += 1; // any in-flight list no longer speaks for the form
    hypervApplyStorageDomains(selects, []);
    return;
  }

  // Same generation rule as hypervSwitchHosts: the newest REQUEST owns the
  // form, so a rapid cluster change cannot have an older cluster's volume
  // list land after the newer one's.
  hypervClusterChangeGen += 1;
  var gen = hypervClusterChangeGen;
  $.ajax({
    url: url + '/' + encodeURIComponent(cluster) + '/available_storage_domains',
    type: 'GET',
    dataType: 'json',
    success: function (data) {
      if (gen !== hypervClusterChangeGen) { return; }
      hypervApplyStorageDomains(selects, (data && data.results) || []);
    },
    error: function () {
      if (gen !== hypervClusterChangeGen) { return; }
      // Silence keeps the server-rendered choices standing.
    },
  });
}

function hypervApplyStorageDomains(selects, domains) {
  var names = domains.map(function (domain) { return domain.name; });
  selects.each(function () {
    var $select = $(this);
    var current = $select.val() || '';
    var html = '<option value=""></option>';
    names.forEach(function (name) {
      var esc = String(name).replace(/&/g, '&amp;').replace(/</g, '&lt;')
        .replace(/>/g, '&gt;').replace(/"/g, '&quot;');
      html += '<option value="' + esc + '">' + esc + '</option>';
    });
    $select.html(html);
    $select.val(names.indexOf(current) !== -1 ? current : '');
  });
}
