# frozen_string_literal: true

require 'test_helper'
require 'ostruct'
require_relative '../support/scvmm_lifecycle_double'

# Real ERB rendering — the deploy scripts' `ERB.new(...).src | ruby -c`
# "test" only syntax-checked the compiled source and NEVER executed it against a
# Hyperv instance, so the private endpoint_cluster call (a 500 at render time on
# EVERY resource edit form) and the dead `<select onload=...>` shipped through
# every gate. These render the shipped partials through the real Rails view
# stack against a real ForemanHyperv::Hyperv with a Fog.mock! client.
#
# Partials take their inputs as LOCALS (f, compute_resource, new_host, new_vm);
# only the VM index reads an instance variable (@vms). Passing locals as
# `assigns:` turns every `f.` into an undefined-name error, which is why the
# first version of this file could never pass.
#
# The onload assertions pin the fix: <select> never fires onload, so the
# first-load pass now rides a DOM-ready binding in the plugin's JS.
# Core's form partial chain (layouts/base.html.erb via core's form_computers)
# pulls in javascript_include_tag('late_load'); the packaged test env has no
# webpack entry for it and sprockets-rails froze its resolution options at boot,
# so runtime config.assets toggles do not help. Prepend a view-level rescue that
# returns an empty tag ONLY for Sprockets::FileNotFound — this test asserts view
# logic, not asset resolution, and every other view error still propagates.
module AssetTolerantRender
  def javascript_include_tag(*sources, **options)
    super
  rescue Sprockets::FileNotFound
    # raw helper-level raise; also covers the Template-wrapped form re-raised
    # from a nested render whose boundary is above this frame
    ''
  end
end
# The hook, not a bare prepend: ActionView::Base monkey-patches belong on
# the load hook (Rails/ActiveSupportOnLoad), and the hook fires immediately
# here because the booted test app has already loaded it.
ActiveSupport.on_load(:action_view) do
  prepend AssetTolerantRender
end

class ComputeResourceViewsRenderTest < ActiveSupport::TestCase
  setup do
    skip 'needs a booted Foreman test app (run via hyperv-sandbox/bin/test-plugin.sh)' \
      unless defined?(ApplicationController) && defined?(ForemanHyperv::Hyperv)
    Fog.mock!
    # Same option shape as ForemanHyperv::Hyperv#fog_client_options; fog
    # requires hyperv_username, and has no hyperv_mock option.
    fog = Fog::Compute.new(provider: :HyperV, hyperv_endpoint: 'https://hyper-v.example.com:5986/wsman',
                           hyperv_username: 'svc', hyperv_password: 'x')
    @cr = ForemanHyperv::Hyperv.new(
      name: 'example-cr', url: 'https://hyper-v.example.com:5986/wsman', user: 'svc', password: 'x'
    )
    @cr.stubs(:client).returns(fog)
    @view = ApplicationController.new.view_context
  end

  def render_partial(partial, locals: {}, assigns: {})
    ApplicationController.render(partial: partial, locals: locals, assigns: assigns, layout: nil)
  end

  test 'compute-resource partials render without raising' do
    cr_form = ActionView::Helpers::FormBuilder.new('compute_resource', @cr, @view, {})
    renders = {
      'compute_resources/form/hyperv' => render_partial('compute_resources/form/hyperv', locals: { f: cr_form }),
      'compute_resources/show/hyperv' => render_partial('compute_resources/show/hyperv',
                                                        locals: { compute_resource: @cr }),
      'compute_resources_vms/index/hyperv' => render_partial('compute_resources_vms/index/hyperv',
                                                             locals: { compute_resource: @cr },
                                                             assigns: { vms: [], compute_resource: @cr })
    }
    renders.each do |partial, html|
      assert_kind_of String, html, partial
      assert_not_includes html, 'undefined method', "#{partial} rendered an error string"
    end
  end

  test 'vm form partials render and bind selectors by JS, not inline onload' do
    # Attribute names are the plugin's own (validate_vm): memory_startup is bytes.
    attrs = OpenStruct.new(cluster_name: 'cluster-a', computer_name: 'node-a',
                           memory_startup: 2.gigabytes, processor_count: 2,
                           switch_id: 'vsw0', size_bytes: 40.gigabytes)
    f = ActionView::Helpers::FormBuilder.new('host[compute_attributes]', attrs, @view, {})
    html = {}
    %w[base volume network].each do |name|
      html[name] = render_partial("compute_resources_vms/form/hyperv/#{name}",
                                  locals: { f: f, compute_resource: @cr, new_host: true, new_vm: true })
      assert_kind_of String, html[name], name
    end
    # The dead-handler class: <select> never fires onload, so dimming never runs on
    # first load. Checked on the RENDERED html and on the ERB source (`onload:` option).
    assert_no_match(/<select[^>]*\bonload=/, html['base'], 'rendered _base still carries <select onload=...>')
    assert_includes html['base'], 'host_compute_attributes_memory_startup_value',
                    'startup memory renders numeric value input'
    mem_unit_select = select_for(html['base'], 'host_compute_attributes_memory_startup_unit')
    refute_nil mem_unit_select, 'startup memory renders unit dropdown'
    %w[MB GB TB].each do |unit|
      assert_includes mem_unit_select, ">#{unit}<", "startup memory unit select offers #{unit}"
    end
    assert_includes html['volume'], 'host_compute_attributes_size_value',
                    'the direct disk row submits a size value'
    direct_unit_select = select_for(html['volume'], 'host_compute_attributes_size_unit')
    refute_nil direct_unit_select, 'the direct disk row renders a size unit select'
    %w[MB GB TB].each do |unit|
      assert_includes direct_unit_select, ">#{unit}<", "the direct disk unit select offers #{unit}"
    end
    base_src = File.read(ForemanHyperv::Engine.root.join('app/views/compute_resources_vms/form/hyperv/_base.html.erb'))
    assert_no_match(/\bonload:/, base_src, 'dead onload: select option back in _base.html.erb')
  end

  test 'the scripts of the disk and adapter rows load once, from the base form' do
    sources = %w[base network volume].index_with do |name|
      File.read(ForemanHyperv::Engine.root.join("app/views/compute_resources_vms/form/hyperv/_#{name}.html.erb"))
    end
    %w[interface_modal_select2.js volume_defaults.js].each do |script|
      assert_equal 1, sources['base'].scan(script).size
      assert_no_match(/#{Regexp.escape(script)}/, sources['network'] + sources['volume'])
    end
  end

  # The cluster-listing flap: the verdict is cached true and the listing
  # fails, so every listing answers empty. The new-host form used to 500 on
  # `computers.first.name` against the empty answer, and the banner caught
  # only PSError — a refused read escaped as a 500 too. The form must render
  # degraded, with the warning banner carrying whatever error propagates.
  test 'the new-host form renders through the empty-list flap and a refused read' do
    attrs = OpenStruct.new(cluster_name: nil, computer_name: nil,
                           memory_startup: 2.gigabytes, processor_count: 2)
    f = ActionView::Helpers::FormBuilder.new('host[compute_attributes]', attrs, @view, {})
    render_base = lambda do
      render_partial('compute_resources_vms/form/hyperv/base',
                     locals: { f: f, compute_resource: @cr, new_host: true, new_vm: true })
    end

    @cr.stubs(:clusters).returns([])
    @cr.stubs(:form_computers).returns([])

    html = render_base.call
    assert_kind_of String, html
    assert_nil attrs.computer_name, 'the empty listing answers no default instead of raising'
    assert_includes html, 'Firmware', 'the rest of the form still renders'

    @cr.unstub(:form_computers)
    @cr.stubs(:form_computers).raises(ForemanHyperv::OperationRefused.new('node addressing refused'))

    refused = render_base.call
    assert_includes refused, 'alert-warning', 'a refused read rides the warning banner, not a 500'
    assert_includes refused, 'node addressing refused'
    assert_includes refused, 'ForemanHyperv::OperationRefused',
                    'the error names itself in its own message'
  end

  # The show partial claims the one-shell display batch (get_vm_display_summary)
  # before walking any association, and claims it exactly once.
  def vm_double
    stub(
      name: 'web1', id: '94f8b7b0-2a1d-4a1d-9f2e-6c0f1d2e3a4b',
      identity: '94f8b7b0-2a1d-4a1d-9f2e-6c0f1d2e3a4b',
      generation: :UEFI, generation_num: 2, firmware: stub(secure_boot: 'On'),
      processor_count: 2, memory_startup: 2.gigabytes, memory_maximum: 4.gigabytes,
      memory_minimum: 1.gigabyte, dynamic_memory_enabled: false,
      network_adapters: [], hard_drives: [],
      computer_name: 'NODE1', state: 'Running', status: 'Ok', notes: '',
      checkpoint_count: 0
    )
  end

  def stub_show_context
    @cr.stubs(:cluster_ha_settings).returns(stub(found?: false))
    @cr.stubs(:persisted?).returns(true)
    @cr.stubs(:id).returns(7)
  end

  test 'the vm form renders the boot-disk selectors and round-trips their stored values' do
    attrs = OpenStruct.new(cluster_name: 'cluster-a', computer_name: 'node-a',
                           memory_startup: 2.gigabytes, processor_count: 2,
                           iso_upload_storage: 'C:\VMs', bootdisk_mode: 'full')
    f = ActionView::Helpers::FormBuilder.new('host[compute_attributes]', attrs, @view, {})
    @cr.stubs(:storage_roots).returns(['C:\VMs', 'C:\ClusterStorage\Volume1'])

    html = render_partial('compute_resources_vms/form/hyperv/base',
                          locals: { f: f, compute_resource: @cr, new_host: true, new_vm: true })

    assert_includes html, 'host_compute_attributes_iso_upload_storage', 'the UI writer of the key bootdisk reads'
    assert_includes html, 'C:\ClusterStorage\Volume1', 'the host-reported roots are the choices'
    assert_includes html, 'host_compute_attributes_bootdisk_mode'
    assert_includes html, 'Small config image'
    assert_includes html, 'Complete ISO image'
    assert_match(/<option selected="selected" value="full">/, html,
                 'the stored media mode pre-selects, so an edit round-trip keeps it')
    assert_match(/<option selected="selected" value="C:\\VMs">/, html,
                 'the stored storage root pre-selects (the rebuild round-trip)')
  end

  # The production shape of the new-machine form: core wraps @vm — the preview
  # new_vm answers — in the builder, and the selects read the object's values
  # through public_send. The OpenStruct legs answer everything; this one answers
  # only what fog and the extensions declare — the shape that caught the
  # boot-device select and the nested-attributes writers going missing (core's
  # fields_for keys its collection path off the *_attributes= writers; without
  # them the form renders one phantom row and trips a local it never passes).
  test 'the direct vm form renders against the real preview object' do
    @cr.stubs(:test_connection).returns(true)
    @cr.stubs(:storage_roots).returns(['C:\VMs'])
    vm = @cr.new_vm
    refute_nil vm, 'the preview builds under the mocked client'
    assert vm.respond_to?(:boot_device), 'the boot-device reader the select reads'
    assert vm.respond_to?(:interfaces_attributes=), 'the NIC nested-attributes writer'
    assert vm.respond_to?(:volumes_attributes=), 'the volume nested-attributes writer'
    assert vm.respond_to?(:vm_description), 'the vm_description reader core labels the attribute with'
    assert_match(/CPUs and .* memory/, vm.vm_description.to_s,
                 'the pretty label humanizes the preview (the NumberHelper include is wired)')
    f = ActionView::Helpers::FormBuilder.new('vm', vm, @view, {})
    html = render_partial('compute_resources_vms/form/hyperv/base',
                          locals: { f: f, compute_resource: @cr, new_host: true, new_vm: true })
    assert_match(/<option selected="selected" value="NetworkAdapter">/, html,
                 "the boot-device select renders the preview's answer")
  end

  test 'the vm show partial claims the display batch exactly once' do
    stub_show_context
    vm = vm_double
    vm.expects(:load_display_summary!).once.returns(true)

    html = render_partial('compute_resources_vms/show/hyperv', assigns: { vm: vm, compute_resource: @cr })

    assert_includes html, 'web1'
    assert_includes html, 'SecureBoot'
  end

  test 'the vm show partial answers the SCVMM machine from the control plane row' do
    scvmm_cr = build_scvmm_cr
    scvmm_cr.stubs(:scvmm_cluster_name_for_vm).returns('hv-cluster.example.com')
    nic = stub(mac_address: '00:15:5d:aa:0b:0c', vm_network_name: 'lab-vlan-network',
               logical_switch_name: 'lab-switch')
    disk = stub(name: 'vm-1', path: 'C:\ClusterStorage\Volume1\vm-1.vhdx', size: 32 * 1_073_741_824)
    vm = stub(
      name: 'web1', id: '94f8b7b0-2a1d-4a1d-9f2e-6c0f1d2e3a4b',
      identity: '94f8b7b0-2a1d-4a1d-9f2e-6c0f1d2e3a4b',
      generation: :UEFI, generation_num: 2,
      processor_count: 2, memory_startup: 2.gigabytes, dynamic_memory_enabled: false,
      network_adapters: [nic], hard_drives: [disk],
      computer_name: 'NODE1', state: 'Running', status: 'Ok', notes: '',
      checkpoint_count: 0
    )
    vm.stubs(:load_display_summary!).returns(true)

    html = render_partial('compute_resources_vms/show/hyperv',
                          assigns: { vm: vm, compute_resource: scvmm_cr })

    assert_includes html, 'hv-cluster.example.com', 'the cluster names itself through the cached fabric'
    assert_includes html, 'lab-vlan-network', 'the NICs answer as the fabric names them'
    assert_includes html, 'C:\ClusterStorage\Volume1\vm-1.vhdx', 'the disks ride path + size, never a VHD object'
    assert_no_match(/SecureBoot/, html, 'the firmware read is direct-only')
    assert_no_match(/Failover priority/, html, 'the direct role listing never rides the SCVMM page')
  end

  # The checkpoint card gates its lazy list on the count the display read
  # already answered: a machine with no checkpoints pays no extra WinRM call,
  # a nil count (the leg failed) falls back to the lazy read, and a failed
  # lazy read rides an honest line — the page never dies on the card.
  test 'a machine with no checkpoints pays no extra call for its card' do
    stub_show_context
    vm = vm_double
    vm.expects(:load_display_summary!).returns(true)
    @cr.expects(:vm_checkpoints).never

    html = render_partial('compute_resources_vms/show/hyperv', assigns: { vm: vm, compute_resource: @cr })

    assert_includes html, 'None', 'the card answers from the count alone'
    assert_not_includes html, 'Delete all checkpoints below'
  end

  test 'a user who may not destroy a machine sees the checkpoints without a delete link' do
    stub_show_context
    vm = vm_double
    vm.stubs(:checkpoint_count).returns(1)
    vm.stubs(:load_display_summary!).returns(true)
    @cr.stubs(:vm_checkpoints).with(vm).returns([{ id: 'cp-1', name: 'before-upgrade' }])
    viewer = User.new(login: 'viewer', admin: false)
    html = User.as(viewer) do
      render_partial('compute_resources_vms/show/hyperv', assigns: { vm: vm, compute_resource: @cr })
    end

    assert_includes html, 'before-upgrade'
    assert_includes html, 'Delete all checkpoints below'
    assert_no_match(/data-confirm="Delete checkpoint/, html)
  end

  test 'a nil count falls back to the lazy list, and a failed lazy read rides an honest line' do
    stub_show_context
    vm = vm_double
    vm.stubs(:checkpoint_count).returns(nil)
    vm.expects(:load_display_summary!).returns(true)
    @cr.stubs(:vm_checkpoints).with(vm).returns(
      [{ id: 'cp-1', name: 'before-upgrade', creation_time: '2026-01-01T00:00:00.0000000Z' }]
    )

    html = User.as_anonymous_admin do
      render_partial('compute_resources_vms/show/hyperv', assigns: { vm: vm, compute_resource: @cr })
    end

    assert_includes html, 'before-upgrade'
    assert_includes html, '2026-01-01T00:00:00.0000000Z'
    assert_includes html, 'Create checkpoint'
    assert_match(/data-confirm="Revert .* to checkpoint before-upgrade\?/, html)
    assert_match(/data-confirm="Delete checkpoint before-upgrade\?"/, html,
                 'the delete button carries the confirmation the run names the checkpoint')

    flap = vm_double
    flap.stubs(:checkpoint_count).returns(nil)
    flap.expects(:load_display_summary!).returns(true)
    @cr.stubs(:vm_checkpoints).with(flap).raises(Fog::Hyperv::Errors::ServiceError, 'the host flapped')

    html = render_partial('compute_resources_vms/show/hyperv', assigns: { vm: flap, compute_resource: @cr })

    assert_includes html, 'could not be read', 'the failed lazy read rides an honest line, never a dead page'
  end

  test 'the SCVMM card lists the control plane rows with their own time key' do
    scvmm_cr = build_scvmm_cr
    scvmm_cr.stubs(:scvmm_cluster_name_for_vm).returns('hv-cluster.example.com')
    vm = stub(
      name: 'web1', id: '94f8b7b0-2a1d-4a1d-9f2e-6c0f1d2e3a4b',
      identity: '94f8b7b0-2a1d-4a1d-9f2e-6c0f1d2e3a4b',
      generation: :UEFI, generation_num: 2,
      processor_count: 2, memory_startup: 2.gigabytes, dynamic_memory_enabled: false,
      network_adapters: [], hard_drives: [],
      computer_name: 'NODE1', state: 'Running', status: 'Ok', notes: '',
      checkpoint_count: 1
    )
    vm.stubs(:load_display_summary!).returns(true)
    scvmm_cr.expects(:vm_checkpoints).with(vm).returns(
      [{ id: 'cp-9', name: 'before-upgrade', added_time: '2026-01-01T00:00:00Z' }]
    )

    html = render_partial('compute_resources_vms/show/hyperv', assigns: { vm: vm, compute_resource: scvmm_cr })

    assert_includes html, 'before-upgrade'
    assert_includes html, '2026-01-01T00:00:00Z', 'the SCVMM row carries added_time — the card rides either key'
  end

  # The compute-resource show partial shows the non-secret transport settings
  # with their honest defaults, and never renders the key passphrase (or the
  # password) — the show page is a display surface, not a secrets reader.
  test 'the show partial renders the non-secret settings and never the key passphrase' do
    @cr.hyperv_transport = 'kerberos'
    @cr.hyperv_realm = 'LAB.EXAMPLE'
    @cr.hyperv_service = 'WSMAN'
    @cr.hyperv_ca_trust_path = '/etc/pki/ca-trust/ca.pem'
    @cr.hyperv_client_cert = '/etc/pki/client.crt'
    @cr.hyperv_client_key = '/etc/pki/client.key'
    @cr.hyperv_key_pass = 's3cr3t-passphrase'
    @cr.hyperv_node_overrides = "node2 = 192.0.2.2\n"
    @cr.hyperv_operation_timeout = 100
    @cr.hyperv_receive_timeout = 130
    @cr.hyperv_cache_ttl_seconds = 600

    html = render_partial('compute_resources/show/hyperv', locals: { compute_resource: @cr })

    [
      'WinRM Transport', 'kerberos',
      'Kerberos Realm', 'LAB.EXAMPLE',
      'Kerberos Service', 'WSMAN',
      'Verify TLS Certificate',
      'CA Trust Path', '/etc/pki/ca-trust/ca.pem',
      'Client Certificate', '/etc/pki/client.crt',
      'Client Key', '/etc/pki/client.key',
      'Cluster Node Overrides', 'node2 = 192.0.2.2',
      'WinRM Operation Timeout', '100',
      'WinRM Receive Timeout', '130',
      'Cache TTL (seconds)', '600'
    ].each { |fragment| assert_includes html, fragment }
    assert_not_includes html, 's3cr3t-passphrase', 'the key passphrase is a secret and stays unrendered'
    assert_not_includes html, 'x</', 'the password is a secret and stays unrendered'
  end

  test 'the show partial answers unset settings with their defaults' do
    html = render_partial('compute_resources/show/hyperv', locals: { compute_resource: @cr })

    assert_includes html, 'Automatic (chosen from the other settings)'
    assert_includes html, 'Yes', 'an unset TLS verification reads the verified default'
    assert_includes html, "#{ForemanHyperv::TransportSettings::WINRM_OPERATION_TIMEOUT}</td>"
    assert_includes html, "#{ForemanHyperv::TransportSettings::WINRM_RECEIVE_TIMEOUT}</td>"
    assert_includes html, "#{ForemanHyperv::ClusterInventory::CLUSTER_CACHE_EXPIRY.to_i}</td>"
    assert_not_includes html, 's3cr3t'
  end

  # A failed registration read must not let the page look complete: it names
  # the computers it did not hear from, says the missing set is unknown when
  # the cluster's computer list itself failed, and stays quiet on a listing
  # that dropped nobody.
  test 'the vm index page names the cluster computers whose reads failed' do
    render_index = lambda do
      render_partial('compute_resources_vms/index/hyperv',
                     locals: { compute_resource: @cr },
                     assigns: { vms: [], compute_resource: @cr })
    end

    @cr.unreachable_cluster_computers = ['NODE2']
    html = render_index.call
    assert_includes html, 'NODE2'
    assert_includes html, 'read failure'
    assert_includes html, 'alert-warning'
    assert_not_includes html, 'colspan="7"'

    @cr.unreachable_cluster_computers = :unreadable
    assert_includes render_index.call, 'did not answer'

    @cr.unreachable_cluster_computers = nil
    assert_not_includes render_index.call, 'alert-warning'

    @cr.unreachable_cluster_computers = []
    assert_not_includes render_index.call, 'alert-warning'
  end

  # ---- the SCVMM mode's form surface ---------------------------------------------
  #
  # The SCVMM partials render ONLY on an SCVMM resource (the direct bodies
  # above are the byte-identical gate); the fabric behind them is the same
  # cached read the API endpoint answers (the Fog.mock! fixtures), and a
  # failed read rides the warning banner — never a 500 mid-form.

  CLOUD_ID = 'a1b2c3d4-e5f6-4a7b-8c9d-0e1f2a3b4c5d'
  NETWORK_ID = '1a2b3c4d-5e6f-4a7b-8c9d-0e1f2a3b4c5d'
  SUBNET_ID = '2b3c4d5e-6f7a-4b8c-9d0e-1f2a3b4c5d6e'

  def build_scvmm_cr
    cr = ForemanHyperv::Hyperv.new(
      name: 'scvmm-cr', url: 'http://vmm.example:5985/wsman', user: 'svc', password: 'x'
    )
    cr.hyperv_management_mode = 'scvmm'
    # The mock client carries the management mode too: client.scvmm? is the
    # seam the fog collections and the SCVMM preview answer through.
    cr.stubs(:client).returns(
      Fog::Compute.new(provider: :HyperV, hyperv_endpoint: 'http://vmm.example:5985/wsman',
                       hyperv_username: 'svc', hyperv_password: 'x', hyperv_management_mode: :scvmm)
    )
    # The member-route path helper needs the persisted id the real pages carry.
    cr.stubs(:id).returns(7)
    cr
  end

  test 'the cr form renders the management-mode surface, gated by the mode' do
    direct_form = ActionView::Helpers::FormBuilder.new('compute_resource', @cr, @view, {})
    direct_html = render_partial('compute_resources/form/hyperv', locals: { f: direct_form })
    assert_includes direct_html, 'compute_resource_hyperv_management_mode'
    assert_match(/data-hyperv-scvmm-fields class="hide"/, direct_html,
                 'the direct resource renders the SCVMM fields hidden')

    scvmm_cr = build_scvmm_cr
    scvmm_form = ActionView::Helpers::FormBuilder.new('compute_resource', scvmm_cr, @view, {})
    scvmm_html = render_partial('compute_resources/form/hyperv', locals: { f: scvmm_form })
    assert_no_match(/data-hyperv-scvmm-fields class="hide"/, scvmm_html,
                    'the SCVMM resource renders the fields visible')
    %w[hyperv_scvmm_server hyperv_scvmm_port hyperv_scvmm_job_timeout].each do |key|
      assert_includes scvmm_html, "compute_resource_#{key}"
    end
    assert_includes scvmm_html, 'SCVMM server'
  end

  test 'the show partial renders the mode rows behind the mode' do
    direct_html = render_partial('compute_resources/show/hyperv', locals: { compute_resource: @cr })
    assert_includes direct_html, 'Management Mode'
    assert_includes direct_html, 'Direct (Hyper-V on the WinRM endpoint)'
    assert_not_includes direct_html, 'SCVMM Server'

    scvmm_html = render_partial('compute_resources/show/hyperv',
                                locals: { compute_resource: build_scvmm_cr })
    assert_includes scvmm_html, 'SCVMM management server'
    assert_includes scvmm_html, 'localhost', 'the server default is the honest blank'
    assert_includes scvmm_html, "#{ForemanHyperv::ScvmmSettings::SCVMM_DEFAULT_PORT}</td>"
    assert_includes scvmm_html, "#{ForemanHyperv::ScvmmSettings::SCVMM_JOB_TIMEOUT_DEFAULT}</td>"
  end

  # One rendered <select> block by field id. The choices guards scope to it
  # instead of the whole page: the recorded fabric can name the same string in
  # two selects (the cloud's name is also a host group's), where a whole-page
  # inclusion would pass on an empty select.
  def select_for(html, field_id)
    html[%r{<select[^>]*id="#{field_id}"[^>]*>.*?</select>}m]
  end

  test 'the vm form partials render the scvmm surface the mock fabric names' do
    attrs = OpenStruct.new(memory_startup: 2.gigabytes, processor_count: 2)
    f = ActionView::Helpers::FormBuilder.new('host[compute_attributes]', attrs, @view, {})
    scvmm_cr = build_scvmm_cr
    locals = { f: f, compute_resource: scvmm_cr, new_host: true, new_vm: true }

    base = render_partial('compute_resources_vms/form/hyperv/base', locals: locals)
    %w[cloud_id host_group_id vm_host placement_path vm_template_id hardware_profile_id
       storage_classification_id iso_upload_storage bootdisk_mode].each do |key|
      assert_includes base, "host_compute_attributes_#{key}", "the SCVMM base renders #{key}"
    end
    # The choices guard reads the fabric the partial reads — the same projection
    # (scvmm_clouds over the recorded fixture), never a hardcoded name — so a
    # fixture re-record changes the names, not the invariant the test names. An
    # empty fabric would pass the loop vacuously, so the naming itself is asserted.
    cloud_names = scvmm_cr.scvmm_clouds.pluck(:name)
    refute_empty cloud_names, 'the recorded fabric names the clouds; the guard would be vacuous'
    cloud_select = select_for(base, 'host_compute_attributes_cloud_id')
    refute_nil cloud_select, 'the base renders the cloud select the choices ride'
    cloud_names.each { |name| assert_includes cloud_select, name, 'the fabric clouds are the choices' }
    # The same guard for the bootdisk writer's choices: the fabric's CSV rows
    # name the roots the select renders (the derivation rides the rows), so the
    # loop tracks a re-record; scoped to the select — a root string could ride
    # another field's text.
    csv_names = scvmm_cr.scvmm_csvs.pluck(:name)
    refute_empty csv_names, 'the recorded fabric names the CSVs; the guard would be vacuous'
    csv_select = select_for(base, 'host_compute_attributes_iso_upload_storage')
    refute_nil csv_select, 'the base renders the bootdisk-storage select the choices ride'
    csv_names.each { |name| assert_includes csv_select, name, 'the bootdisk writer rides the derived CSV roots' }

    network = render_partial('compute_resources_vms/form/hyperv/network', locals: locals)
    %w[vm_network_id vm_subnet_id logical_switch_id port_classification_id
       mac_address_pool_id ipv4_address_type ipv4_address_pool_id ipv6_address_type
       ipv6_address_pool_id vlan_id].each do |key|
      assert_includes network, "host_compute_attributes_#{key}", "the SCVMM NIC row renders #{key}"
    end
    refute_includes network, 'host_compute_attributes_mac_address_type',
                    'every SCVMM MAC is static: the type select is gone'
    # The same fixture-independent guard for the NIC row's choices: the fabric
    # names the VM networks, and the row must render them (the re-record
    # replaced the old hardcoded network name the same way it replaced the
    # cloud's — the masked half of the same pairing delta).
    network_names = scvmm_cr.scvmm_vm_networks.pluck(:name)
    refute_empty network_names, 'the recorded fabric names the VM networks; the guard would be vacuous'
    network_select = select_for(network, 'host_compute_attributes_vm_network_id')
    refute_nil network_select, 'the NIC row renders the VM Network select the choices ride'
    network_names.each { |name| assert_includes network_select, name, 'the fabric VM networks are the choices' }
    assert_includes network, 'data-hyperv-scvmm-isolation', 'the isolation badge rides the row'

    volume = render_partial('compute_resources_vms/form/hyperv/volume', locals: locals)
    %w[name bus lun path size].each do |key|
      assert_includes volume, "host_compute_attributes_#{key}", "the SCVMM disk row renders #{key}"
    end
    assert_includes volume, 'host_compute_attributes_size_value',
                    'the SCVMM disk row submits a size value'
    size_unit_select = select_for(volume, 'host_compute_attributes_size_unit')
    refute_nil size_unit_select, 'the SCVMM disk row renders a size unit select'
    %w[MB GB TB].each do |unit|
      assert_includes size_unit_select, ">#{unit}<", "the SCVMM disk unit select offers #{unit}"
    end
    assert_includes base, 'host_compute_attributes_tpm_enabled',
                    'the SCVMM form renders the TPM checkbox'
    assert_includes base, 'Virtual TPM', 'the TPM checkbox carries the direct mode label'
    tpm_tags = base.scan(/<input[^>]*>/).select { |tag| tag.include?('[tpm_enabled]') }
    assert tpm_tags.any? { |tag| tag.include?('type="checkbox"') && tag.include?('value="true"') },
           'the TPM checkbox submits the true vocabulary'
  end

  # The OpenStruct leg above answers every method — the shape that hid the
  # form-seam 500. These legs render the same partials against the REAL fog
  # objects the page carries: the preview the SCVMM new_vm answers, the NIC
  # and disk rows the preview children build. A missing reader is a 500 here
  # by construction — Tags::Base#value public_sends the form object without
  # a respond_to? guard.
  test 'the scvmm base partial renders against the real preview object and round-trips placement' do
    scvmm_cr = build_scvmm_cr
    scvmm_cr.stubs(:test_connection).returns(true)
    vm = scvmm_cr.new_vm(
      vm_host: 'node1.example.com',
      vm_template_id: '4c5d6e7f-8091-4a2b-3c4d-5e6f708192a3',
      hardware_profile_id: '5d6e7f80-91a2-4b3c-4d5e-6f708192a3b4',
      storage_classification_id: '6e7f8091-a2b3-4c4d-5e6f-708192a3b4c5'
    )
    refute_nil vm, 'the preview builds under the mocked client'
    assert_kind_of Fog::Hyperv::Compute::Server, vm
    assert_equal 'node1.example.com', vm.vm_host, 'the named placement round-trips the form object'

    f = ActionView::Helpers::FormBuilder.new('vm', vm, @view, {})
    html = render_partial('compute_resources_vms/form/hyperv/base',
                          locals: { f: f, compute_resource: scvmm_cr, new_host: true, new_vm: true })
    %w[vm_cloud_id vm_host_group_id vm_vm_host vm_placement_path vm_vm_template_id
       vm_hardware_profile_id vm_storage_classification_id vm_iso_upload_storage
       vm_bootdisk_mode].each do |id|
      assert_includes html, id
    end
  end

  test 'the scvmm network and volume partials render against real fog child objects' do
    scvmm_cr = build_scvmm_cr
    nic = scvmm_cr.new_interface(vm_network_id: NETWORK_ID, vlan_id: 100)
    assert_kind_of Fog::Hyperv::Compute::NetworkAdapter, nic
    # The shadow guard: the NIC-row keys ride as FOG
    # attributes — a prepend attr_accessor would strand them in ivars and
    # break compute_attributes, change-detect, and the integer coercion.
    assert_equal NETWORK_ID, nic.compute_attributes[:vm_network_id]
    assert_equal 100, nic.compute_attributes[:vlan_id]

    nic_f = ActionView::Helpers::FormBuilder.new('vm[interfaces_attributes][new_interfaces]', nic, @view, {})
    nic_html = render_partial('compute_resources_vms/form/hyperv/network',
                              locals: { f: nic_f, compute_resource: scvmm_cr, new_host: true, new_vm: true })
    %w[vm_network_id vm_subnet_id logical_switch_id port_classification_id
       mac_address mac_address_pool_id ipv4_address_type ipv4_address_pool_id
       ipv6_address_type ipv6_address_pool_id vlan_id].each do |key|
      assert_includes nic_html, "vm_interfaces_attributes_new_interfaces_#{key}"
    end
    refute_includes nic_html, 'vm_interfaces_attributes_new_interfaces_mac_address_type',
                    'every SCVMM MAC is static: the type select is gone'

    hdd = scvmm_cr.new_volume
    assert_kind_of Fog::Hyperv::Compute::HardDrive, hdd
    # A fresh SCVMM disk row pre-fills the first-disk shape: name from the
    # file it will hold, bus 0, lun 0. Explicit values always win.
    assert_equal 'Disk', hdd.name
    assert_equal 0, hdd.bus
    assert_equal 0, hdd.lun
    named = scvmm_cr.new_volume(bus: 1, lun: 2, name: 'data1')
    assert_equal 'data1', named.name
    assert_equal 1, named.bus
    assert_equal 2, named.lun
    hdd_f = ActionView::Helpers::FormBuilder.new('vm[volumes_attributes][new_volumes]', hdd, @view, {})
    hdd_html = render_partial('compute_resources_vms/form/hyperv/volume',
                              locals: { f: hdd_f, compute_resource: scvmm_cr, new_host: true, new_vm: true })
    %w[name bus lun path size].each do |key|
      assert_includes hdd_html, "vm_volumes_attributes_new_volumes_#{key}"
    end
    assert_match(/value="Disk" name="vm\[volumes_attributes\]\[new_volumes\]\[name\]"/, hdd_html,
                 'the fresh disk row renders pre-populated with its name')
    assert_match(/value="0" name="vm\[volumes_attributes\]\[new_volumes\]\[bus\]"/, hdd_html,
                 'the fresh disk row renders pre-populated with bus 0')
    assert_match(/value="0" name="vm\[volumes_attributes\]\[new_volumes\]\[lun\]"/, hdd_html,
                 'the fresh disk row renders pre-populated with lun 0')
    assert_includes hdd_html, 'Bus 0, LUN 1 is reserved for the boot-disk DVD drive',
                    'the form warns that bus 0 lun 1 belongs to the DVD drive'
    assert_includes hdd_html, 'vm_volumes_attributes_new_volumes_disk_type',
                    'the fresh disk row offers a disk type'
    assert_match(/<label[^>]*for="disk_type"[^>]*>Disk type/, hdd_html,
                 'the disk type select carries a label so it lines up with the other fields')
  end

  # The form-to-create leg: the only one that crosses the view-to-create seam
  # end to end. The emitted name attributes — the wrapper's nesting, the
  # partials' keys — parse into the params the create gate reads, and the
  # composed NIC children prove the intent rode the whole way. The row key
  # rides the submission's shape: the wrapper's template row (new_interfaces)
  # is the gate's own delete-a-template key; a real row rides its index.
  test 'the rendered form names parse into the create the wrapper composes' do
    scvmm_cr = build_scvmm_cr
    scvmm_cr.stubs(:test_connection).returns(true)
    vm = scvmm_cr.new_vm

    base_f = ActionView::Helpers::FormBuilder.new('vm', vm, @view, {})
    base_html = render_partial('compute_resources_vms/form/hyperv/base',
                               locals: { f: base_f, compute_resource: scvmm_cr, new_host: true, new_vm: true })
    nic = scvmm_cr.new_interface
    row_f = ActionView::Helpers::FormBuilder.new('vm[interfaces_attributes][0]', nic, @view, {})
    row_html = render_partial('compute_resources_vms/form/hyperv/network',
                              locals: { f: row_f, compute_resource: scvmm_cr, new_host: true, new_vm: true })

    # The plain-input names only: the CPU/memory rows ride React inputs whose
    # names live in the component props, not in name attributes — and the
    # create gate reads them from vm_instance_defaults, not from this form.
    emitted = (base_html + row_html).scan(/name="([^"]+)"/).flatten
    values = { '[cloud_id]' => CLOUD_ID, '[placement_path]' => 'C:\\VMs\\vm-form',
               '[vm_network_id]' => NETWORK_ID, '[vm_subnet_id]' => SUBNET_ID }
    query = values.map do |suffix, value|
      name = emitted.find { |emitted_name| emitted_name.end_with?(suffix) }
      refute_nil name, "the rendered form emits no name ending #{suffix}"
      "#{name}=#{value}"
    end.join('&')

    attrs = Rack::Utils.parse_nested_query(query).fetch('vm').merge('name' => 'vm-from-form')

    # The create leg rides the lifecycle double: the fabric named, the
    # compound create recorded — the same gates the API path rides.
    scvmm_cr.stubs(:client).returns(TestSupport::ScvmmLifecycleFogDouble.new(new_scvmm_vm: completed_answer))
    scvmm_cr.stubs(:scvmm_clouds).returns([{ id: CLOUD_ID, name: 'cloud-1', host_group_ids: [] }])
    scvmm_cr.stubs(:scvmm_vm_networks).returns([{ id: NETWORK_ID, name: 'net-1', isolation_type: 'NoIsolation' }])
    scvmm_cr.stubs(:scvmm_vm_subnets).returns([{ id: SUBNET_ID, name: 'subnet-1', vm_network_id: NETWORK_ID,
                                                 subnet_vlans: [100] }])

    scvmm_cr.create_vm(attrs)

    intent = scvmm_cr.client.last_kwargs(:new_scvmm_vm)
    assert_equal 'vm-from-form', intent[:name]
    assert_equal CLOUD_ID, intent[:cloud]
    assert_equal [{ vm_network: NETWORK_ID, vm_subnet: SUBNET_ID,
                    mac_address_pool: scvmm_cr.scvmm_mac_pools.first[:id] }], intent[:network_adapters]
  end

  def completed_answer
    { vm: { id: '6cc7ff7b-2d34-4b52-8f97-5f0fef77e04e', scvmm_id: '0f9e8d7c-6b5a-4938-2c1b-0a9f8e7d6c5b',
            name: 'vm-from-form', state: :Running },
      job: nil, completed: true }
  end

  # The cross-mode invariant: every provider partial renders
  # against a real fog object in BOTH modes. The render IS the reader check —
  # Tags::Base#value public_sends every form-read key, so a key the model
  # lacks is a 500 here by construction; the stub legs green no matter what
  # ships, this leg fails on exactly the "form reads key X, model lacks it"
  # regression class.
  test 'every provider partial renders against a real fog object in both modes' do
    @cr.stubs(:test_connection).returns(true)
    @cr.stubs(:storage_roots).returns(['C:\\VMs'])
    scvmm_cr = build_scvmm_cr
    scvmm_cr.stubs(:test_connection).returns(true)

    modes = {
      'direct' => [@cr, @cr.new_vm, @cr.new_interface, @cr.new_volume],
      'scvmm' => [scvmm_cr, scvmm_cr.new_vm, scvmm_cr.new_interface, scvmm_cr.new_volume]
    }
    modes.each do |mode, (cr, vm, nic, hdd)|
      assert_kind_of Fog::Hyperv::Compute::Server, vm, "#{mode} preview"
      base_f = ActionView::Helpers::FormBuilder.new('vm', vm, @view, {})
      network_f = ActionView::Helpers::FormBuilder.new('vm[interfaces_attributes][0]', nic, @view, {})
      volume_f = ActionView::Helpers::FormBuilder.new('vm[volumes_attributes][0]', hdd, @view, {})
      base = render_partial('compute_resources_vms/form/hyperv/base',
                            locals: { f: base_f, compute_resource: cr, new_host: true, new_vm: true })
      network = render_partial('compute_resources_vms/form/hyperv/network',
                               locals: { f: network_f, compute_resource: cr, new_host: true, new_vm: true })
      volume = render_partial('compute_resources_vms/form/hyperv/volume',
                              locals: { f: volume_f, compute_resource: cr, new_host: true, new_vm: true })
      [base, network, volume].each_with_index do |html, index|
        assert_kind_of String, html, "#{mode} partial #{index}"
        assert_not_includes html, 'undefined method', "#{mode} partial #{index} rendered an error string"
      end
    end
  end

  test 'the scvmm partials never render on a direct resource' do
    attrs = OpenStruct.new(memory_startup: 2.gigabytes, processor_count: 2)
    f = ActionView::Helpers::FormBuilder.new('host[compute_attributes]', attrs, @view, {})
    locals = { f: f, compute_resource: @cr, new_host: true, new_vm: true }

    base = render_partial('compute_resources_vms/form/hyperv/base', locals: locals)
    network = render_partial('compute_resources_vms/form/hyperv/network', locals: locals)
    volume = render_partial('compute_resources_vms/form/hyperv/volume', locals: locals)

    [base, network, volume].each_with_index do |html, index|
      assert_not_includes html, 'cloud_id', "the direct surface grew the SCVMM placement (row #{index})"
      assert_not_includes html, 'vm_network_id', "the direct surface grew the SCVMM NIC (row #{index})"
    end
    assert_not_includes base, 'hypervScvmm', 'the direct base never loads the SCVMM cascade'
  end

  # The cascade once filtered the VM Network dropdown by cloud.vm_network_ids —
  # a key SCVMM 2025 never answers (always a phantom null), so selecting any
  # Cloud blanked the dropdown. The source-level guard pins the deletion; the
  # live option-count leg rides the ui-smoke script's SCVMM arm.
  test 'the scvmm cascade keeps the phantom cloud-network filter deleted' do
    js = File.read(ForemanHyperv::Engine.root.join('app/assets/javascripts/foreman_hyperv/compute_resource_scvmm.js'))

    assert_no_match(/cloud\.vm_network_ids/, js,
                    'the phantom cloud.vm_network_ids filter blanks VM Network on every cloud selection')
  end

  test 'the scvmm form renders degraded through a failed fabric read' do
    scvmm_cr = build_scvmm_cr
    scvmm_cr.stubs(:scvmm_fabric).raises(Fog::Hyperv::Errors::ServiceError, 'the fabric read dropped')
    attrs = OpenStruct.new(memory_startup: 2.gigabytes, processor_count: 2)
    f = ActionView::Helpers::FormBuilder.new('host[compute_attributes]', attrs, @view, {})
    locals = { f: f, compute_resource: scvmm_cr, new_host: true, new_vm: true }

    base = render_partial('compute_resources_vms/form/hyperv/base', locals: locals)
    assert_includes base, 'alert-warning', 'the failed read rides the banner, not a 500'
    assert_includes base, 'the fabric read dropped'
    assert_includes base, 'Cloud', 'the rest of the form still renders'

    network = render_partial('compute_resources_vms/form/hyperv/network', locals: locals)
    assert_includes network, 'alert-warning'
  end

  # The form fixes: the dead byte initializer leaves the volume partial, both
  # base surfaces load the shared helpers, and the storage dropdowns keep the
  # raw name/root as the value while the text shows free space.
  test 'the volume partial rides no dead initializer and the bases load the common JS' do
    attrs = OpenStruct.new(memory_startup: 2.gigabytes, processor_count: 2)
    f = ActionView::Helpers::FormBuilder.new('host[compute_attributes]', attrs, @view, {})
    locals = { f: f, compute_resource: @cr, new_host: true, new_vm: true }

    volume = render_partial('compute_resources_vms/form/hyperv/volume', locals: locals)
    assert_not_includes volume, 'initByte', 'the browser TypeError initializer is gone'

    # The shared-helper include rides both base sources: the test env's asset
    # resolution is frozen at boot, so the rendered tag answers empty — the
    # source is the honest assertion (the same shape as the cascade guards).
    %w[base base_scvmm].each do |name|
      src = File.read(ForemanHyperv::Engine.root.join(
                        "app/views/compute_resources_vms/form/hyperv/_#{name}.html.erb"
                      ))
      assert_match(/compute_resource_common\.js/, src, "#{name} loads the shared helpers")
    end
  end

  # The create-only selects carry the lock the cascade reads: on Edit Host they
  # render disabled AND locked, and the JS never clears or re-enables them.
  test 'the edit form locks the create-only selects the cascade must never re-enable' do
    scvmm_cr = build_scvmm_cr
    f = ActionView::Helpers::FormBuilder.new('host[compute_attributes]', scvmm_cr.new_vm, @view, {})
    locals = { f: f, compute_resource: scvmm_cr, new_host: false, new_vm: false }

    html = render_partial('compute_resources_vms/form/hyperv/base_scvmm', locals: locals)

    %w[cloud_id host_group_id vm_template_id hardware_profile_id].each do |key|
      tag = html[/<select[^>]*name="[^"]*\[#{key}\]"[^>]*>/]
      refute_nil tag, "the edit form renders no #{key} select to lock"
      assert_includes tag, 'data-scvmm-locked="true"', "#{key} rides the lock"
      assert_match(/\bdisabled=/, tag, "#{key} renders disabled on edit")
    end
  end

  test 'the storage domain label shows free space and degrades to the bare name' do
    full = ForemanHyperv::Hyperv::ApiStorageDomain.new('Volume1', 'Volume1', 90.gigabytes, 45.gigabytes, nil)
    assert_equal 'Volume1 (45 GB free / 90 GB)', @view.hyperv_storage_domain_label(full)

    blind = ForemanHyperv::Hyperv::ApiStorageDomain.new('Volume2', 'Volume2', nil, nil, nil)
    assert_equal 'Volume2', @view.hyperv_storage_domain_label(blind)
    assert_equal 'C:\\ClusterStorage\\Volume3',
                 @view.hyperv_storage_domain_label('C:\\ClusterStorage\\Volume3')
  end

  # The SCVMM boot-disk dropdown: the CSV's sizings ride the label, the value
  # stays the derived root the bootdisk seam's attribution reads.
  test 'the scvmm boot-disk dropdown labels the CSV free space and keeps the root as value' do
    scvmm_cr = build_scvmm_cr
    scvmm_cr.stubs(:scvmm_csvs).returns([{ cluster_name: 'cluster-1', name: 'CSV1',
                                           capacity: 90.gigabytes, free_space: 45.gigabytes }])
    f = ActionView::Helpers::FormBuilder.new('host[compute_attributes]', scvmm_cr.new_vm, @view, {})
    locals = { f: f, compute_resource: scvmm_cr, new_host: true, new_vm: true }

    html = render_partial('compute_resources_vms/form/hyperv/base_scvmm', locals: locals)

    assert_includes html, 'value="C:\\ClusterStorage\\CSV1"', 'the value stays the derived root'
    assert_includes html, '45 GB free / 90 GB', 'the CSV\'s free space rides the label'
  end

  # The machine settings ride the shared form surface: the dynamic-memory
  # toggle (the shared JS drives the min/max pair), the three-state HA select,
  # and — on edit, from the machine's own cluster's fabric hosts — the
  # preferred-owner list in its failover priority order.
  test 'the scvmm form carries the dynamic-memory, HA, and owner settings' do
    scvmm_cr = build_scvmm_cr
    scvmm_cr.stubs(:scvmm_clusters).returns([{ id: 'c1', name: 'cluster-1' }])
    scvmm_cr.stubs(:scvmm_hosts).returns(
      [{ id: 'h1', name: 'node-a', host_cluster_id: 'c1' },
       { id: 'h2', name: 'node-b', host_cluster_id: 'c1' }]
    )
    attrs = OpenStruct.new(host_cluster_name: 'cluster-1', preferred_owners: ['node-b'],
                           dynamic_memory_enabled: true, memory_minimum: 1.gigabyte,
                           memory_maximum: 4.gigabytes, highly_available: nil)
    display_hydrated = false
    attrs.define_singleton_method(:persisted?) { true }
    attrs.define_singleton_method(:load_display_summary!) { display_hydrated = true }
    f = ActionView::Helpers::FormBuilder.new('host[compute_attributes]', attrs, @view, {})
    locals = { f: f, compute_resource: scvmm_cr, new_host: false, new_vm: false }

    html = render_partial('compute_resources_vms/form/hyperv/base_scvmm', locals: locals)

    assert display_hydrated, 'the edit form eagerly hydrates the display summary'
    assert_includes html, 'host_compute_attributes_dynamic_memory_enabled', 'the dynamic-memory checkbox'
    assert_includes html, 'host_compute_attributes_memory_minimum', 'the minimum rides the toggle'
    assert_includes html, 'host_compute_attributes_memory_maximum', 'the maximum rides the toggle'
    assert_includes html, 'host_compute_attributes_highly_available', 'the HA select'
    assert_includes html, 'Automatic (clustered host + CSV)', 'the three-state select names Automatic'
    assert_includes html, 'host_compute_attributes_preferred_owners', 'the owner list'
    owner_select = html[%r{<select[^>]*name="[^"]*preferred_owners[^"]*"[^>]*>.*?</select>}m]
    refute_nil owner_select, 'the owner multi-select renders'
    lead = owner_select.index('value="node-b"')
    rest = owner_select.index('value="node-a"')
    refute_nil lead, 'the current owner rides an option'
    refute_nil rest, 'the cluster\'s remaining hosts ride options'
    assert_operator lead, :<, rest, 'the current owner leads: an untouched save re-submits the same order'
  end

  # The placement path and the disk path are both optional: SCVMM picks the
  # machine's volume (the roomiest free CSV, or the first volume that fits),
  # and a pathless disk inherits the machine's own placement.
  test 'the scvmm placement and disk paths render optional' do
    scvmm_cr = build_scvmm_cr
    f = ActionView::Helpers::FormBuilder.new('host[compute_attributes]', scvmm_cr.new_vm, @view, {})
    locals = { f: f, compute_resource: scvmm_cr, new_host: true, new_vm: true }

    html = render_partial('compute_resources_vms/form/hyperv/base_scvmm', locals: locals)
    placement = html[/<input[^>]*name="[^"]*\[placement_path\]"[^>]*>/]
    refute_nil placement, 'the placement path field renders'
    assert_no_match(/required/, placement, 'the placement path is optional: SCVMM picks a volume')

    attrs = OpenStruct.new(name: 'data1', bus: 0, lun: 1, size: 32.gigabytes)
    vf = ActionView::Helpers::FormBuilder.new('host[volumes_attributes][0]', attrs, @view, {})
    volume = render_partial('compute_resources_vms/form/hyperv/volume',
                            locals: { f: vf, compute_resource: scvmm_cr, new_host: true, new_vm: true })
    disk_path = volume[/<input[^>]*name="[^"]*\[path\]"[^>]*>/]
    refute_nil disk_path, 'the disk path field renders'
    assert_no_match(/required/, disk_path, 'a pathless disk inherits the machine placement')
  end

  test 'the direct disk form and boot-disk dropdown label what the rows name' do
    domain = ForemanHyperv::Hyperv::ApiStorageDomain.new('Volume1', 'C:\\ClusterStorage\\Volume1',
                                                         90.gigabytes, 45.gigabytes, nil)
    @cr.stubs(:endpoint_cluster).returns(OpenStruct.new(name: 'cluster-1'))
    @cr.stubs(:form_storage_domains).returns([domain])
    @cr.stubs(:storage_roots).returns(['C:\\ClusterStorage\\Volume9'])
    attrs = OpenStruct.new(memory_startup: 2.gigabytes, processor_count: 2)
    f = ActionView::Helpers::FormBuilder.new('host[compute_attributes]', attrs, @view, {})
    locals = { f: f, compute_resource: @cr, new_host: true, new_vm: true }

    volume = render_partial('compute_resources_vms/form/hyperv/volume', locals: locals)
    assert_includes volume, 'value="Volume1"', 'the disk placement value stays the raw name'
    assert_includes volume, '45 GB free / 90 GB'

    base = render_partial('compute_resources_vms/form/hyperv/base', locals: locals)
    assert_includes base, 'value="C:\\ClusterStorage\\Volume9"'
    assert_not_includes base, 'free /', 'a host-reported root names no capacity: the bare root stands'
  end

  # ---- web UI console rendering ---------------------------------------------

  def console_vm_double(ready:)
    stub(
      name: 'web1', identity: '94f8b7b0-2a1d-4a1d-9f2e-6c0f1d2e3a4b',
      processor_count: 2, memory_startup: 2.gigabytes, computer_name: 'NODE1',
      ready?: ready, state: (ready ? 'Running' : 'Off')
    )
  end

  test 'the vm index partial renders a Console link only for a running machine' do
    stub_show_context
    @cr.stubs(:unreachable_cluster_computers).returns(nil)
    @cr.stubs(:vm_registration).returns(stub(state: :ok, label: 'NODE1'))

    render_index = lambda do |vm|
      User.as_anonymous_admin do
        render_partial('compute_resources_vms/index/hyperv',
                       locals: { compute_resource: @cr, authorizer: Authorizer.new(User.current) },
                       assigns: { vms: [vm], compute_resource: @cr })
      end
    end

    running = render_index.call(console_vm_double(ready: true))
    assert_includes running, 'Console', 'a running machine offers its console'
    assert_match(%r{href="[^"]*/vms/94f8b7b0-2a1d-4a1d-9f2e-6c0f1d2e3a4b/console"}, running,
                 'the Console link rides the console route for this machine')

    stopped = render_index.call(console_vm_double(ready: false))
    assert_not_includes stopped, 'Console', 'an off machine offers no console link'
  end

  def render_console_template(descriptor)
    ApplicationController.render(template: 'hosts/console/hyperv',
                                 assigns: { console: descriptor.to_h, host: nil },
                                 layout: nil)
  end

  test 'the hyperv console template renders the RDP download and connection details' do
    descriptor = ForemanHyperv::ConsoleDescriptor.new(
      name: 'web1', vm_id: '94f8b7b0-2a1d-4a1d-9f2e-6c0f1d2e3a4b', host: 'hv.example.com'
    )

    html = render_console_template(descriptor)

    assert_includes html, 'download=1', 'the RDP file downloads from the same-origin console route'
    assert_not_includes html, 'data:application/x-rdp;base64,', 'avoids Edge-blocked data: URI downloads'
    assert_includes html, 'download="web1.rdp"', 'the download keeps the descriptor filename'
    assert_includes html, 'hv.example.com'
    assert_includes html, '2179'
    assert_includes html, '94f8b7b0-2a1d-4a1d-9f2e-6c0f1d2e3a4b'
    assert_includes html, 'xfreerdp3 /v:hv.example.com /vmconnect:94f8b7b0-2a1d-4a1d-9f2e-6c0f1d2e3a4b /cert:tofu'
    assert_no_match(/:2179/, html[%r{<code>.*?</code>}m], 'the default port stays out of the CLI target')
  end

  test 'the hyperv console template renders a custom port in the FreeRDP command' do
    descriptor = ForemanHyperv::ConsoleDescriptor.new(
      name: 'web1', vm_id: '94f8b7b0-2a1d-4a1d-9f2e-6c0f1d2e3a4b', host: 'hv.example.com', port: 2180
    )

    html = render_console_template(descriptor)

    assert_includes html, 'xfreerdp3 /v:hv.example.com:2180 /vmconnect:94f8b7b0-2a1d-4a1d-9f2e-6c0f1d2e3a4b /cert:tofu'
  end

  test 'the hyperv console template does not double-bracket an IPv6 host' do
    descriptor = ForemanHyperv::ConsoleDescriptor.new(
      name: 'web1', vm_id: '94f8b7b0-2a1d-4a1d-9f2e-6c0f1d2e3a4b', host: '2001:db8::10'
    )

    html = render_console_template(descriptor)

    assert_includes html, '[2001:db8::10]'
    assert_no_match(/\[\[/, html, 'the descriptor already brackets the IPv6 literal')
    assert_includes html, 'xfreerdp3 /v:[2001:db8::10] /vmconnect:94f8b7b0-2a1d-4a1d-9f2e-6c0f1d2e3a4b /cert:tofu'
  end

  test 'the compute resource form and show partials render the console host overrides' do
    @cr.hyperv_console_overrides = "node2 = 192.0.2.2\n"

    cr_form = ActionView::Helpers::FormBuilder.new('compute_resource', @cr, @view, {})
    form_html = render_partial('compute_resources/form/hyperv', locals: { f: cr_form })
    assert_includes form_html, 'compute_resource_hyperv_console_overrides'
    assert_includes form_html, 'node2 = 192.0.2.2'

    show_html = render_partial('compute_resources/show/hyperv', locals: { compute_resource: @cr })
    assert_includes show_html, 'Console Host Overrides'
    assert_includes show_html, 'node2 = 192.0.2.2'
  end
end
