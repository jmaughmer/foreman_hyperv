// Number a new disk row as it is added: <host short name>_disk_<n>, with
// bus/lun allocated in order. The DVD drive takes SCSI bus 0, LUN 1 by
// default (Add-VMDvdDrive names no controller), so that slot is skipped:
// the first disk is bus 0 lun 0, the next bus 0 lun 2, then lun 3 and up
// to 63, then bus 1 lun 0 and on. ES5, because eslint runs with ecmaVersion 5.

// The nth disk's slot, counting every row in DOM order (persisted rows
// keep their own bus/lun; a new row takes the slot its position names).
function hypervDiskSlot(index, skipZero) {
  var slot = 0;
  for (var bus = 0; bus <= 3; ++bus) {
    for (var lun = 0; lun <= 63; ++lun) {
      if (bus === 0 && lun === 1) { continue; }
      if (skipZero && bus === 0 && lun === 0) { continue; }
      if (slot === index) { return { bus: bus, lun: lun }; }
      slot += 1;
    }
  }
  return { bus: 0, lun: skipZero ? 2 : 0 };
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
  var rows = row.closest('#storage_volumes').querySelectorAll('.removable-item');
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
  var slot = hypervDiskSlot(index, skipZero);
  var busField = row.querySelector('input[name$="[bus]"]');
  var lunField = row.querySelector('input[name$="[lun]"]');
  if (busField && !busField.disabled) { busField.value = String(slot.bus); }
  if (lunField && !lunField.disabled) { lunField.value = String(slot.lun); }
}

// The partial renders once per row, so bind only once.
if (!window.hypervVolumeDefaultsBound) {
  window.hypervVolumeDefaultsBound = true;
  $(document).on('nested:fieldAdded', 'form', function (event) {
    var field = event.field && event.field[0];
    if (!field || !field.closest || !field.closest('#storage_volumes')) { return; }
    hypervNumberDiskRow(field);
  });
}