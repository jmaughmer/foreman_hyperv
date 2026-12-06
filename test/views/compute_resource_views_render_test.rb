# frozen_string_literal: true

require 'test_helper'
require 'ostruct'

# Real ERB rendering (fix S7.1) — the deploy scripts' `ERB.new(...).src | ruby -c`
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
    base_src = File.read(ForemanHyperv::Engine.root.join('app/views/compute_resources_vms/form/hyperv/_base.html.erb'))
    assert_no_match(/\bonload:/, base_src, 'dead onload: select option back in _base.html.erb')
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
  # before walking any association, and claims it exactly once; a fog without
  # the batch (Mock, or an older pair) renders through the lazy path untouched.
  def vm_double
    stub(
      name: 'web1', id: '94f8b7b0-2a1d-4a1d-9f2e-6c0f1d2e3a4b',
      generation: :UEFI, generation_num: 2, firmware: stub(secure_boot: 'On'),
      processor_count: 2, memory_startup: 2.gigabytes, memory_maximum: 4.gigabytes,
      memory_minimum: 1.gigabyte, dynamic_memory_enabled: false,
      network_adapters: [], hard_drives: [],
      computer_name: 'NODE1', state: 'Running', status: 'Ok', notes: ''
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
    @cr.stubs(:bootdisk_storage_roots).returns(['C:\VMs', 'C:\ClusterStorage\Volume1'])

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
                 'the stored storage root pre-selects (N9 rebuild round-trip)')
  end

  test 'the vm show partial claims the display batch exactly once' do
    stub_show_context
    vm = vm_double
    vm.expects(:load_display_summary!).once.returns(true)

    html = render_partial('compute_resources_vms/show/hyperv', assigns: { vm: vm, compute_resource: @cr })

    assert_includes html, 'web1'
    assert_includes html, 'SecureBoot'
  end

  test 'the vm show partial renders through the lazy path without the batch' do
    stub_show_context
    vm = vm_double
    vm.stubs(:respond_to?).returns(false)

    html = render_partial('compute_resources_vms/show/hyperv', assigns: { vm: vm, compute_resource: @cr })

    assert_includes html, 'web1'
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

    @cr.unreachable_cluster_computers = :unreadable
    assert_includes render_index.call, 'did not answer'

    @cr.unreachable_cluster_computers = nil
    assert_not_includes render_index.call, 'alert-warning'

    @cr.unreachable_cluster_computers = []
    assert_not_includes render_index.call, 'alert-warning'
  end
end
