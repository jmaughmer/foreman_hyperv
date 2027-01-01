// Number a new disk row as it is added: <host short name>_disk_<n>, with
// bus/lun allocated in order. The DVD drive takes SCSI bus 0, LUN 1 by
// default (Add-VMDvdDrive names no controller), so that slot is skipped:
// the first disk is bus 0 lun 0, the next bus 0 lun 2, then lun 3 and up
// to 63, then bus 1 lun 0 and on.

// Pick the first free SCSI (bus, lun) slot not in occupied, skipping bus 0
// lun 1 (reserved for the boot-disk DVD drive) and optionally bus 0 lun 0
// (occupied by a cloned template's OS disk).
function hypervDiskSlot(index, skipZero, occupied) {
  var used = occupied || {};
  var slot = 0;
  for (var bus = 0; bus <= 3; ++bus) {
    for (var lun = 0; lun <= 63; ++lun) {
      if (bus === 0 && lun === 1) { continue; }
      if (skipZero && bus === 0 && lun === 0) { continue; }
      if (used[bus + ':' + lun]) { continue; }
      if (occupied || slot === index) { return { bus: bus, lun: lun }; }
      slot += 1;
    }
  }
  return { bus: 0, lun: skipZero ? 2 : 0 };
}

// Collect bus:lun keys already assigned on other visible volume rows so an
// added disk on Edit Host never collides with an existing persisted disk.
function hypervOccupiedDiskSlots(container, excludeRow) {
  var occupied = {};
  var rows = container.querySelectorAll('.removable-item');
  for (var i = 0; i < rows.length; ++i) {
    if (rows[i] === excludeRow || rows[i].closest('.volumes_fields_template')) { continue; }
    var del = rows[i].querySelector('input[name$="[_delete]"], input[name$="[_destroy]"]');
    if (del && (del.value === '1' || del.value === 'true')) { continue; }
    var busEl = rows[i].querySelector('input[name$="[bus]"]');
    var lunEl = rows[i].querySelector('input[name$="[lun]"]');
    if (busEl && lunEl && String(busEl.value || '').trim() !== '' && String(lunEl.value || '').trim() !== '') {
      occupied[String(busEl.value).trim() + ':' + String(lunEl.value).trim()] = true;
    }
  }
  return occupied;
}

// The host's short name: the first label of the name field, whatever form
// carries it (host create, VM create). Falls back to 'disk' when no name
// field answers yet.
function hypervVolumeHostShortName() {
  var selectors = ['input[name="host[name]"]', 'input[name="vm[name]"]', 'input[name$="[name]"]'];
  for (var i = 0; i < selectors.length; ++i) {
    var el = document.querySelector(selectors[i]);
    if (el && String(el.value || '').trim() !== '') {
      return String(el.value).split('.')[0];
    }
  }
  return 'disk';
}

function hypervNumberDiskRow(row) {
  var container = row.closest('#storage_volumes');
  if (!container) { return; }
  var rows = container.querySelectorAll('.removable-item');
  var index = -1;
  for (var i = 0; i < rows.length; ++i) {
    if (rows[i].closest('.volumes_fields_template')) { continue; }
    index += 1;
    if (rows[i] === row) { break; }
  }
  if (index < 0) { return; }

  var nameField = row.querySelector('input[name$="[name]"], input[name$="[basename]"]');
  if (nameField && !nameField.disabled) {
    var current = String(nameField.value || '').trim();
    // A name the operator typed stands; the template default and a previous
    // auto-number are replaced.
    if (current === '' || current === 'Disk' || /_disk_\d+$/.test(current)) {
      nameField.value = hypervVolumeHostShortName() + '_disk_' + (index + 1);
    }
  }

  var tmpl = document.querySelector('select[name$="[vm_template_id]"]');
  var skipZero = Boolean(tmpl && String(tmpl.value || '').trim() !== '');
  var occupied = hypervOccupiedDiskSlots(container, row);
  var slot = hypervDiskSlot(index, skipZero, occupied);
  var busField = row.querySelector('input[name$="[bus]"]');
  var lunField = row.querySelector('input[name$="[lun]"]');
  if (busField && !busField.disabled) { busField.value = String(slot.bus); }
  if (lunField && !lunField.disabled) { lunField.value = String(slot.lun); }
}

// Foreman core's _volumes.html.erb omits "+ Add Volume" when editing an
// existing VM (new_vm == false), even though it still renders the nested
// .volumes_fields_template and Hyper-V/SCVMM both support adding disks on edit.
function hypervEnsureAddVolumeButton() {
  var container = document.querySelector('#storage_volumes .children_fields');
  if (!container) { return; }
  if (!container.querySelector('.volumes_fields_template')) { return; }
  if (document.querySelector('#storage_volumes a.add_nested_fields[data-association="volumes"]') ||
      container.querySelector('a.add_nested_fields[data-association="volumes"]')) { return; }

  var t = typeof __ === 'function' ? __ : function (s) { return s; };
  var link = document.createElement('a');
  link.className = 'info add_nested_fields btn btn-primary';
  link.setAttribute('data-association', 'volumes');
  link.setAttribute('title', t('add new storage volume'));
  link.setAttribute('href', '#');
  link.textContent = '+ ' + t('Add Volume');
  link.addEventListener('click', function (event) {
    event.preventDefault();
    if (typeof window.add_child_node === 'function') {
      window.add_child_node(link);
    }
  });
  container.appendChild(link);
}

// The partial renders once per row, so bind only once.
if (!window.hypervVolumeDefaultsBound) {
  window.hypervVolumeDefaultsBound = true;
  $(document).on('nested:fieldAdded', 'form', function (event) {
    var field = event.field && event.field[0];
    if (!field || !field.closest || !field.closest('#storage_volumes')) { return; }
    hypervNumberDiskRow(field);
  });
  $(document).ready(hypervEnsureAddVolumeButton);
  $(document).ajaxComplete(hypervEnsureAddVolumeButton);
}
hypervEnsureAddVolumeButton();