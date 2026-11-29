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
                                                             assigns: { vms: [] })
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
end
