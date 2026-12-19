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
  ['compute_resource_common.js', 'compute_resource_scvmm.js'].forEach(name => {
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
    <input id="host_compute_attributes_memory_maximum" disabled><input id="vm_memory_minimum" disabled>`);
  const toggle = find('#toggle');

  toggle.checked = true;
  window.hypervDynamicMemoryChange(toggle);
  assert.equal(find('#host_compute_attributes_memory_maximum').disabled, false);
  assert.equal(find('#vm_memory_minimum').disabled, false);

  toggle.checked = false;
  window.hypervDynamicMemoryChange(toggle);
  assert.equal(find('#host_compute_attributes_memory_maximum').disabled, true);
  assert.equal(find('#vm_memory_minimum').disabled, true);
});

test('a storage label shows the sizes only when both are known', () => {
  const { window } = open('');
  const gib = 1073741824;

  assert.equal(window.hypervFormatStorageLabel('Volume1', 50 * gib, 90 * gib), 'Volume1 (50.0 GB free / 90.0 GB)');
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
