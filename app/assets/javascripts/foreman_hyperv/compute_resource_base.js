// Selects never fire onload, so the host select's first-load dimming runs here.
// The cluster select needs no first-load pass: a disabled one (Edit Host) changes
// nothing, a blank one (multi-cluster) keeps the server-rendered options, and a
// preselected one (single cluster) already shows them — the view preselects only
// when it also renders the options.
// Handlers are fail-open: a failed fetch or empty selection leaves the server-rendered choices standing.
$(document).ready(function () {
  $('#host_compute_attributes_computer_name, #compute_attribute_vm_attrs_computer_name')
    .each(function () {
      if ($(this).prop('disabled')) { return; }
      hypervHostChange(this);
    });
  // The CR form's mode select: the server rendered the SCVMM fieldset's initial
  // visibility, so the first-load pass only re-asserts it (a disabled select
  // changes nothing).
  $('select[name$="[hyperv_management_mode]"]').each(function () {
    if ($(this).prop('disabled')) { return; }
    hypervManagementModeChange(this);
  });
});

// The CR form's management-mode selector reveals the SCVMM fieldset. The
// fields submit empty while hidden and the writers normalize, so a mode
// switch never leaks a stale value.
function hypervManagementModeChange(item) {
  var fields = $(item).closest('form').find('[data-hyperv-scvmm-fields]');
  if (fields.length === 0) { return; }

  if (String($(item).val() || '') === 'scvmm') {
    fields.removeClass('hide').show();
  } else {
    fields.addClass('hide').hide();
  }
}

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
  // Ask the endpoint which switches this node answers; options the node is
  // proven to lack are dimmed. The save-time model gate is the enforcement.
  hypervFilterSwitchesForHost(item);
}

// The map is cached per resource+cluster; a generation number makes the newest request, not the last response, own the form.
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
      // Failed reads are not cached; the caller fails open.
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
        $select.after($('<span class="hyperv-switch-hosts-note help-block"></span>').text(note));
      }
    });
  };

  if (!$(hostSelect).data('hyperv-switch-hosts-url')) {
    // No endpoint wired: nothing to say.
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
        // Only a name the node is proven to lack gets dimmed; blanks and
        // unknown GUIDs stay exactly where they were.
        if (name === undefined) { return; }
        $(this).prop('disabled', presentLower.indexOf(String(name).toLowerCase()) === -1);
      });
    });
  });
}

// The row's own container: the provider fieldset, or the bare field group
// when the partial renders outside one. ES5 on purpose — the lint gate runs
// the repo's eslintrc, whose default ecmaVersion is 5.
function hypervVLANParent(item) {
  var selectors = ['fieldset.compute_attributes', 'div.fields'];
  for (var i = 0; i < selectors.length; ++i) {
    var found = Array.prototype.filter.call(document.querySelectorAll(selectors[i]), function (el) {
      return el.contains(item);
    })[0];
    if (found) { return found; }
  }
  return undefined;
}

// Bootstrap's .hide is display:none !important; toggling the inline style
// alone loses to it, so the class is toggled with it — in both directions.
function hypervVLANModeChange(item) {
  var parent = hypervVLANParent(item);
  if (!parent) { return; }

  var all = '[data-hyperv-vlan-mode]';
  $(parent.querySelectorAll(all)).addClass('hide').hide();
  $(parent.querySelectorAll(all + ' input')).attr('disabled', true);
  $(parent.querySelectorAll(all + ' select')).attr('disabled', true);

  var mode = String($(item).val() || '').toLowerCase();
  var id = '[data-hyperv-vlan-mode="' + mode + '"]';
  $(parent.querySelectorAll(id)).removeClass('hide').show();
  $(parent.querySelectorAll(id + ' input')).removeAttr('disabled');
  $(parent.querySelectorAll(id + ' select')).removeAttr('disabled');

  if (mode === 'private') {
    // Both secondary inputs carry required; only the active one may stay
    // enabled, or the hidden required field blocks the submit as unfocusable.
    var privateSelect = parent.querySelector('[data-hyperv-vlan-mode="private"] select');
    if (privateSelect) { hypervVLANPrivateModeChange(privateSelect); }
  }
}

function hypervVLANPrivateModeChange(item) {
  var parent = hypervVLANParent(item);
  if (!parent) { return; }

  var all = '[data-hyperv-vlan-private-mode]';
  $(parent.querySelectorAll(all)).addClass('hide').hide();
  $(parent.querySelectorAll(all + ' input')).attr('disabled', true);

  var id = String($(item).val() || '') === 'Promiscuous'
    ? '[data-hyperv-vlan-private-mode="plural"]'
    : '[data-hyperv-vlan-private-mode="singular"]';
  $(parent.querySelectorAll(id)).removeClass('hide').show();
  $(parent.querySelectorAll(id + ' input')).removeAttr('disabled');
}

// A cluster change refills every datastore select in the form (the Add Volume template included).
// A failed fetch keeps the server-rendered options; a selection survives only while the new list still offers it.
var hypervClusterChangeGen = 0;
function hypervClusterChange(item) {
  var $form = $(item).closest('form');

  // A cluster change re-keys the switch-hosts map (its cache key carries the
  // cluster): re-dim every switch select against the new cluster's answers.
  $form.find('select[name$="computer_name]"]').each(function () {
    hypervFilterSwitchesForHost(this);
  });

  var url = $(item).data('hyperv-storage-domains-base-url');
  if (!url) { return; }

  var selects = $form.find('select[name$="[datastore]"]');
  if (selects.length === 0) { return; }

  var cluster = $(item).val() || '';
  if (cluster === '') {
    // No cluster named: nothing to place on, and nothing to name.
    hypervClusterChangeGen += 1; // any in-flight list no longer speaks for the form
    hypervApplyStorageDomains(selects, []);
    return;
  }

  // Newest request wins: an older cluster's list cannot land after a newer one's.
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
