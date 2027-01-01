// Shared ES5 form helpers: dynamic memory toggle, storage labels, and DOM option rebuild.
function hypervDynamicMemoryChange(item) {
  var toIter = [
    '#host_compute_attributes_memory_maximum',
    '#host_compute_attributes_memory_minimum',
    '#host_compute_attributes_memory_maximum_value',
    '#host_compute_attributes_memory_maximum_unit',
    '#host_compute_attributes_memory_minimum_value',
    '#host_compute_attributes_memory_minimum_unit',
    '#compute_attribute_vm_attrs_memory_maximum',
    '#compute_attribute_vm_attrs_memory_minimum',
    '#compute_attribute_vm_attrs_memory_maximum_value',
    '#compute_attribute_vm_attrs_memory_maximum_unit',
    '#compute_attribute_vm_attrs_memory_minimum_value',
    '#compute_attribute_vm_attrs_memory_minimum_unit',
    '#vm_memory_maximum',
    '#vm_memory_minimum',
    '#vm_memory_maximum_value',
    '#vm_memory_maximum_unit',
    '#vm_memory_minimum_value',
    '#vm_memory_minimum_unit',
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

// Positive bytes to "90 GB" or "1.5 TB", the same text as Ruby's number_to_human_size
// (three digits). Anything else answers null.
function hypervFormatBytes(bytes) {
  var units = ['Bytes', 'KB', 'MB', 'GB', 'TB', 'PB'];
  var num = Number(bytes);
  var unit = 0;
  if (!isFinite(num) || num <= 0) { return null; }
  while (num >= 1024 && unit < units.length - 1) {
    num /= 1024;
    unit += 1;
  }
  return Number(num.toPrecision(3)) + ' ' + units[unit];
}

// A storage option's text: "Volume1 (45 GB free / 90 GB)" when the row
// names both sizings, the bare name otherwise. The option's VALUE always
// stays the raw name/root — the label is display only.
function hypervFormatStorageLabel(name, freeBytes, capacityBytes) {
  var text = name === undefined || name === null ? '' : String(name);
  var free = hypervFormatBytes(freeBytes);
  var cap = hypervFormatBytes(capacityBytes);
  if (free === null || cap === null) { return text; }
  return text + ' (' + free + ' free / ' + cap + ')';
}

// Rebuild a select from [value, text] pairs. textContent never parses, so no name can inject
// markup. The selection is kept when the new list still has it.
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
