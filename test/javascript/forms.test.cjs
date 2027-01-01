// The form scripts, run in a simulated browser page. From the repository root:
//   npm install --no-save jsdom@26 jquery@3
//   node --test test/javascript/forms.test.cjs
const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const { JSDOM } = require('jsdom');
const jquery = require('jquery');

const SCRIPTS = path.join(__dirname, '../../app/assets/javascripts/foreman_hyperv');

// A page with the given form. `requests` collects the Ajax calls for the test to answer.
function open(html) {
  const { window } = new JSDOM(`<body><form>${html}</form></body>`, { runScripts: 'outside-only' });
  window.$ = window.jQuery = jquery(window);
  const requests = [];
  window.$.ajax = options => { requests.push(options); };
  window.__ = text => text;
  ['compute_resource_common.js', 'compute_resource_base.js', 'compute_resource_scvmm.js'].forEach(name => {
    window.eval(fs.readFileSync(path.join(SCRIPTS, name), 'utf8'));
  });
  return { window, requests, find: selector => window.document.querySelector(selector) };
}

const values = select => Array.from(select.options).map(option => option.value);

const ADAPTER = `
  <div class="removable-item">
    <select name="nic[vm_network_id]" data-hyperv-scvmm-fabric-url="/fabric">
      <option value=""></option><option value="NET-A" selected>a</option><option value="net-b">b</option>
    </select>
    <span data-hyperv-scvmm-isolation></span>
    <select name="nic[vm_subnet_id]" data-hyperv-scvmm-fabric-url="/fabric"><option value="sub-a" selected>a</option></select>
    <select name="nic[ipv4_address_type]"><option value="">-</option><option value="Static">s</option></select>
    <div data-hyperv-scvmm-ipv4-static class="hide"><select name="nic[ipv4_address_pool_id]" disabled></select></div>
    <div data-hyperv-scvmm-ipv6-static class="hide"><select name="nic[ipv6_address_pool_id]" disabled></select></div>
    <input name="nic[vlan_id]" value="7">
  </div>`;

const FABRIC = {
  vm_networks: [{ id: 'net-a', isolation_type: 'NoIsolation' }, { id: 'net-b', isolation_type: 'VLANNetwork' }],
  vm_subnets: [{ id: 'sub-a', name: 'a', vm_network_id: 'net-a' }, { id: 'sub-b', name: 'b', vm_network_id: 'net-b' }],
  ip_pools: [
    { id: 'v4', name: 'v4', vm_subnet_id: 'sub-a', is_ipv6: false },
    { id: 'v6', name: 'v6', vm_subnet_id: 'sub-a', is_ipv6: true },
    { id: 'unknown', name: 'unknown', vm_subnet_id: 'sub-a' },
    { id: 'other', name: 'other', vm_subnet_id: 'sub-b', is_ipv6: false },
  ],
};

test('dynamic memory opens and closes both limits', () => {
  const { window, find } = open(`
    <input type="checkbox" id="toggle">
    <input id="host_compute_attributes_memory_maximum" disabled>
    <input id="host_compute_attributes_memory_maximum_value" disabled>
    <select id="host_compute_attributes_memory_maximum_unit" disabled></select>
    <input id="vm_memory_minimum" disabled>
    <input id="vm_memory_minimum_value" disabled>
    <select id="vm_memory_minimum_unit" disabled></select>`);
  const toggle = find('#toggle');

  toggle.checked = true;
  window.hypervDynamicMemoryChange(toggle);
  assert.equal(find('#host_compute_attributes_memory_maximum').disabled, false);
  assert.equal(find('#host_compute_attributes_memory_maximum_value').disabled, false);
  assert.equal(find('#host_compute_attributes_memory_maximum_unit').disabled, false);
  assert.equal(find('#vm_memory_minimum').disabled, false);
  assert.equal(find('#vm_memory_minimum_value').disabled, false);
  assert.equal(find('#vm_memory_minimum_unit').disabled, false);

  toggle.checked = false;
  window.hypervDynamicMemoryChange(toggle);
  assert.equal(find('#host_compute_attributes_memory_maximum').disabled, true);
  assert.equal(find('#host_compute_attributes_memory_maximum_value').disabled, true);
  assert.equal(find('#host_compute_attributes_memory_maximum_unit').disabled, true);
  assert.equal(find('#vm_memory_minimum').disabled, true);
  assert.equal(find('#vm_memory_minimum_value').disabled, true);
  assert.equal(find('#vm_memory_minimum_unit').disabled, true);
});

test('a storage label shows the sizes only when both are known', () => {
  const { window } = open('');
  const gib = 1073741824;

  assert.equal(window.hypervFormatStorageLabel('Volume1', 50 * gib, 90 * gib), 'Volume1 (50 GB free / 90 GB)');
  assert.equal(window.hypervFormatStorageLabel('Volume1', 50.5 * gib, 90 * gib), 'Volume1 (50.5 GB free / 90 GB)');
  assert.equal(window.hypervFormatStorageLabel('Volume1', 931.5 * gib, 1536 * gib), 'Volume1 (932 GB free / 1.5 TB)');
  assert.equal(window.hypervFormatStorageLabel('Volume1', null, 90 * gib), 'Volume1');
  assert.equal(window.hypervFormatStorageLabel(undefined, 0, 0), '');
});

test('rebuilt options keep a choice that still exists and never become markup', () => {
  const { window, find } = open('<select id="s"><option value="a" selected>a</option></select>');

  window.hypervRebuildOptions(window.$('#s'), [['a', '<b>a</b>'], ['b', 'b']]);
  assert.deepEqual(values(find('#s')), ['', 'a', 'b']);
  assert.equal(find('#s').value, 'a');
  assert.equal(find('#s b'), null);

  window.hypervRebuildOptions(window.$('#s'), [['b', 'b']]);
  assert.equal(find('#s').value, '');
});

test('a host dims the switches it does not have', () => {
  const answer = { id: 1, name: 'cr', switch_hosts: { NODE1: ['LAN'] }, endpoint_switches: [{ id: 'g1', name: 'LAN' }, { id: 'g2', name: 'DMZ' }] };
  // Foreman sends the answer without a root key; a plain rabl view has one.
  [answer, { compute_resource: answer }].forEach(payload => {
    const { window, requests, find } = open(`
      <select id="host" data-hyperv-switch-hosts-url="/switch_hosts"><option value="node1" selected>node1</option></select>
      <select name="nic[switch_id]"><option value=""></option><option value="g1">LAN</option><option value="g2">DMZ</option></select>`);

    window.hypervHostChange(find('#host'));
    assert.equal(requests[0].url, '/switch_hosts');
    requests[0].success(payload);
    assert.equal(find('option[value="g1"]').disabled, false);
    assert.equal(find('option[value="g2"]').disabled, true);
    assert.equal(find('.hyperv-switch-hosts-note'), null);
  });
});

test('a failed switch read dims nothing and says so', () => {
  const { window, requests, find } = open(`
    <select id="host" data-hyperv-switch-hosts-url="/switch_hosts"><option value="node1" selected>node1</option></select>
    <select name="nic[switch_id]"><option value="g2">DMZ</option></select>`);

  window.hypervHostChange(find('#host'));
  requests[0].error();
  assert.equal(find('option[value="g2"]').disabled, false);
  assert.notEqual(find('.hyperv-switch-hosts-note'), null);
});

test('a network offers its own subnets and opens the VLAN field only without isolation', () => {
  const { window, requests, find } = open(ADAPTER);
  const network = find('[name="nic[vm_network_id]"]');
  const vlan = find('[name="nic[vlan_id]"]');

  window.hypervScvmmNetworkChange(network);
  requests[0].success({ fabric: FABRIC });
  assert.deepEqual(values(find('[name="nic[vm_subnet_id]"]')), ['', 'sub-a']);
  assert.equal(find('[data-hyperv-scvmm-isolation]').textContent, 'NoIsolation');
  assert.equal(vlan.disabled, false);
  assert.equal(vlan.value, '7');

  network.value = 'net-b';
  window.hypervScvmmNetworkChange(network);
  assert.deepEqual(values(find('[name="nic[vm_subnet_id]"]')), ['', 'sub-b']);
  assert.equal(vlan.disabled, true);
  assert.equal(vlan.value, '');
  assert.equal(requests.length, 1, 'the second change must use the first answer');
});

test('a subnet offers its own address pools, split by family', () => {
  const { window, requests, find } = open(ADAPTER);

  window.hypervScvmmSubnetChange(find('[name="nic[vm_subnet_id]"]'));
  requests[0].success({ fabric: FABRIC });
  assert.deepEqual(values(find('[name="nic[ipv4_address_pool_id]"]')), ['', 'v4', 'unknown']);
  assert.deepEqual(values(find('[name="nic[ipv6_address_pool_id]"]')), ['', 'v6', 'unknown']);
});

test('a failed fabric read keeps the options and is tried again', () => {
  const { window, requests, find } = open(ADAPTER);
  const network = find('[name="nic[vm_network_id]"]');

  window.hypervScvmmNetworkChange(network);
  requests[0].error();
  assert.deepEqual(values(find('[name="nic[vm_subnet_id]"]')), ['sub-a']);

  window.hypervScvmmNetworkChange(network);
  assert.equal(requests.length, 2);
});

test('only a static address type opens its pool field', () => {
  const { window, find } = open(ADAPTER);
  const type = find('[name="nic[ipv4_address_type]"]');
  const pool = find('[name="nic[ipv4_address_pool_id]"]');

  type.value = 'Static';
  window.hypervScvmmAddressTypeChange(type, 'ipv4');
  assert.equal(pool.disabled, false);
  assert.equal(find('[data-hyperv-scvmm-ipv4-static]').classList.contains('hide'), false);

  type.value = '';
  window.hypervScvmmAddressTypeChange(type, 'ipv4');
  assert.equal(pool.disabled, true);
  assert.equal(find('[data-hyperv-scvmm-ipv6-static]').classList.contains('hide'), true);
});

test('a cloud clears and closes the host group, but a locked select changes nothing', () => {
  const scope = locked => `
    <select name="vm[cloud_id]" ${locked}><option value=""></option><option value="c" selected>c</option></select>
    <select name="vm[host_group_id]"><option value=""></option><option value="g" selected>g</option></select>`;
  const fresh = open(scope(''));
  const group = fresh.find('[name="vm[host_group_id]"]');

  fresh.window.hypervScvmmPlacementScopeChange(fresh.find('[name="vm[cloud_id]"]'), 'cloud');
  assert.equal(group.value, '');
  assert.equal(group.disabled, true);

  const edit = open(scope('data-scvmm-locked="true"'));
  edit.window.hypervScvmmPlacementScopeChange(edit.find('[name="vm[cloud_id]"]'), 'cloud');
  assert.equal(edit.find('[name="vm[host_group_id]"]').value, 'g');
});

test('changing VLAN mode on one NIC row never hides or disables another NIC row', () => {
  const row = id => `
    <div class="fields" id="${id}">
      <select class="mode"><option value="Untagged">Untagged</option><option value="Access">Access</option></select>
      <div data-hyperv-vlan-mode="access" class="hide"><input class="access-vlan" disabled></div>
    </div>`;
  const { window, find } = open(`<div class="fields" id="outer">${row('nic1')}${row('nic2')}</div>`);

  find('#nic1 .mode').value = 'Access';
  window.hypervVLANModeChange(find('#nic1 .mode'));
  assert.equal(find('#nic1 .access-vlan').disabled, false);

  find('#nic2 .mode').value = 'Untagged';
  window.hypervVLANModeChange(find('#nic2 .mode'));
  assert.equal(find('#nic1 .access-vlan').disabled, false, 'NIC 1 stays enabled when NIC 2 changes');
  assert.equal(find('#nic2 .access-vlan').disabled, true);
});

test('choosing a VM template clears storage classification and moves a default 0/0 disk off LUN 0', () => {
  const { window, find } = open(`
    <select name="vm[vm_template_id]"><option value=""></option><option value="t1" selected>t1</option></select>
    <select name="vm[storage_classification_id]"><option value=""></option><option value="sc1" selected>sc1</option></select>
    <div id="storage_volumes">
      <div class="removable-item">
        <input name="vm[volumes_attributes][0][bus]" value="0">
        <input name="vm[volumes_attributes][0][lun]" value="0">
      </div>
    </div>`);

  window.hypervScvmmTemplateChange(find('[name="vm[vm_template_id]"]'));
  assert.equal(find('[name="vm[storage_classification_id]"]').value, '');
  assert.equal(find('[name="vm[storage_classification_id]"]').disabled, true);
  assert.equal(find('[name="vm[volumes_attributes][0][lun]"]').value, '2');

  find('[name="vm[vm_template_id]"]').value = '';
  window.hypervScvmmTemplateChange(find('[name="vm[vm_template_id]"]'));
  assert.equal(find('[name="vm[storage_classification_id]"]').disabled, false);
});

test('the template hint shows inherited devices and hides again', () => {
  const meta = JSON.stringify({
    'with-devices': { nic_count: 2, disk_count: 1 },
    empty: { nic_count: 0, disk_count: 0 },
  });
  const { window, find } = open(`
    <select name="vm[vm_template_id]" data-template-meta='${meta}'>
      <option value=""></option><option value="with-devices" selected>with-devices</option>
      <option value="empty">empty</option>
    </select>
    <div id="hyperv_scvmm_template_hint" class="alert alert-info hide"></div>`);
  const template = find('[name="vm[vm_template_id]"]');
  const hint = find('#hyperv_scvmm_template_hint');

  window.hypervScvmmTemplateChange(template);
  assert.equal(hint.classList.contains('hide'), false);
  assert.match(hint.textContent, /2/);
  assert.match(hint.textContent, /1/);

  template.value = 'empty';
  window.hypervScvmmTemplateChange(template);
  assert.equal(hint.classList.contains('hide'), true);
  assert.equal(hint.textContent, '');

  template.value = 'with-devices';
  template.setAttribute('data-template-meta', '{bad json');
  window.hypervScvmmTemplateChange(template);
  assert.equal(hint.classList.contains('hide'), true);
});

test('edit host restores Add Volume button and skips occupied bus/lun slots', () => {
  const { window, find } = open(`
    <input name="host[name]" value="web1.example.com">
    <fieldset id="storage_volumes">
      <div class="children_fields">
        <div class="volumes_fields_template" style="display:none">
          <div class="removable-item"><input name="v[new][name]" value="Disk"></div>
        </div>
        <div class="removable-item">
          <input name="v[0][name]" value="osdisk" disabled>
          <input name="v[0][bus]" value="0" disabled>
          <input name="v[0][lun]" value="0" disabled>
        </div>
        <div class="removable-item" id="added">
          <input name="v[1][name]" value="Disk">
          <input name="v[1][bus]" value="0">
          <input name="v[1][lun]" value="0">
        </div>
      </div>
    </fieldset>`);
  window.eval(fs.readFileSync(path.join(SCRIPTS, 'volume_defaults.js'), 'utf8'));

  const buttons = window.document.querySelectorAll('#storage_volumes a.add_nested_fields[data-association="volumes"]');
  assert.equal(buttons.length, 1, 'injects + Add Volume when Foreman core omits it on edit');
  window.hypervEnsureAddVolumeButton();
  assert.equal(window.document.querySelectorAll('#storage_volumes a.add_nested_fields[data-association="volumes"]').length, 1);

  window.hypervNumberDiskRow(find('#added'));
  assert.equal(find('[name="v[1][name]"]').value, 'web1_disk_2');
  assert.equal(find('[name="v[1][bus]"]').value, '0');
  assert.equal(find('[name="v[1][lun]"]').value, '2');
});

test('Add Volume button is not duplicated when core renders it outside .children_fields and uses __ helper', () => {
  const { window } = open(`
    <fieldset id="storage_volumes">
      <a class="add_nested_fields" data-association="volumes" href="#">+ Add Volume</a>
      <div class="children_fields">
        <div class="volumes_fields_template" style="display:none">
          <div class="removable-item"><input name="v[new][name]" value="Disk"></div>
        </div>
      </div>
    </fieldset>`);
  window.eval(fs.readFileSync(path.join(SCRIPTS, 'volume_defaults.js'), 'utf8'));

  window.hypervEnsureAddVolumeButton();
  assert.equal(window.document.querySelectorAll('#storage_volumes a.add_nested_fields[data-association="volumes"]').length, 1);

  const i18n = open(`
    <fieldset id="storage_volumes">
      <div class="children_fields">
        <div class="volumes_fields_template" style="display:none">
          <div class="removable-item"><input name="v[new][name]" value="Disk"></div>
        </div>
      </div>
    </fieldset>`);
  i18n.window.__ = text => 'i18n:' + text;
  i18n.window.eval(fs.readFileSync(path.join(SCRIPTS, 'volume_defaults.js'), 'utf8'));

  const link = i18n.window.document.querySelector('#storage_volumes .children_fields a.add_nested_fields[data-association="volumes"]');
  assert.equal(link.getAttribute('title'), 'i18n:add new storage volume');
  assert.equal(link.textContent, '+ i18n:Add Volume');
});
