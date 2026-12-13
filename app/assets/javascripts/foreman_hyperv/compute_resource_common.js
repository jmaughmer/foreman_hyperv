// The helpers the host and VM form surfaces share: the dynamic-memory toggle,
// the byte sizings, and the DOM-built option rebuild. ES5 on purpose — the
// lint gate runs the repo's eslintrc, whose default ecmaVersion is 5.

// The dynamic-memory checkbox drives the min/max pair in every nesting shape
// it renders in — the host form's two wrappers and the VM form's own fields:
// checked enables them, unchecked disables. The save-time gate is the
// enforcement; the toggle only keeps the form honest.
function hypervDynamicMemoryChange(item) {
  var toIter = [
    '#host_compute_attributes_memory_maximum',
    '#host_compute_attributes_memory_minimum',
    '#compute_attribute_vm_attrs_memory_maximum',
    '#compute_attribute_vm_attrs_memory_minimum',
    '#vm_memory_maximum',
    '#vm_memory_minimum',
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

// Positive bytes to "90.0 GB" (one decimal); anything else answers null so
// the caller degrades to the bare name rather than guess.
function hypervFormatGiB(bytes) {
  var num = Number(bytes);
  if (!isFinite(num) || num <= 0) { return null; }
  return (num / 1073741824).toFixed(1) + ' GB';
}

// A storage option's text: "Volume1 (90.0 GB free / 90.0 GB)" when the row
// names both sizings, the bare name otherwise. The option's VALUE always
// stays the raw name/root — the label is display only.
function hypervFormatStorageLabel(name, freeBytes, capacityBytes) {
  var text = name === undefined || name === null ? '' : String(name);
  var free = hypervFormatGiB(freeBytes);
  var cap = hypervFormatGiB(capacityBytes);
  if (free === null || cap === null) { return text; }
  return text + ' (' + free + ' free / ' + cap + ')';
}

// Rebuild a select's options from [value, text] pairs. The DOM builds every
// option — textContent assigns, never parses — so no value or label can ever
// inject markup (zero HTML string concatenation). A blank leads, as the
// server-rendered selects do; the current selection survives only while the
// new list still offers it.
function hypervRebuildOptions(select, pairs) {
  if (select.length === 0) { return; }
  var element = select[0];
  var current = select.val() || '';
  while (element.firstChild) { element.removeChild(element.firstChild); }

  var blank = document.createElement('option');
  blank.value = '';
  element.appendChild(blank);
  var offered = [''];

  for (var i = 0; i < pairs.length; ++i) {
    var pair = pairs[i];
    var value = pair[0] === undefined || pair[0] === null ? '' : String(pair[0]);
    var text = pair[1] === undefined || pair[1] === null ? '' : String(pair[1]);
    var option = document.createElement('option');
    option.value = value;
    option.textContent = text;
    element.appendChild(option);
    offered.push(value);
  }
  select.val(offered.indexOf(current) !== -1 ? current : '');
}
