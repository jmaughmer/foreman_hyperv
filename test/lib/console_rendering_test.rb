# frozen_string_literal: true

require 'test_helper'

class ConsoleRenderingTest < ActiveSupport::TestCase
  # A lightweight controller double. The concern's `console` calls `super`, so
  # the double's parent answers it and records the fall-through; the double
  # records whatever template the concern renders.
  class ParentDouble
    attr_reader :super_called

    def console
      @super_called = true
      :core_console
    end
  end

  class ControllerDouble < ParentDouble
    include ForemanHyperv::ConsoleRendering

    attr_reader :rendered, :sent
    attr_accessor :params

    def initialize
      super
      @params = {}
    end

    def render(template)
      @rendered = template
    end

    def send_data(data, **options)
      @sent = [data, options]
    end
  end

  def build_controller(console_hash)
    ControllerDouble.new.tap { |controller| controller.instance_variable_set(:@console, console_hash) }
  end

  test 'a hyperv console renders the plugin template without calling super' do
    controller = build_controller(type: 'hyperv', name: 'web1')

    assert_equal 'hosts/console/hyperv', controller.console
    assert_equal 'hosts/console/hyperv', controller.rendered
    assert_not controller.super_called, 'the plugin template replaces core console rendering'
  end

  test 'download=1 streams the RDP file as a same-origin attachment' do
    controller = build_controller(
      type: 'hyperv',
      name: 'web1',
      rdp_filename: 'web1.rdp',
      rdp: "full address:s:hv:2179\r\n"
    )
    controller.params = { download: '1' }

    controller.console

    assert_nil controller.rendered
    expected = [
      "full address:s:hv:2179\r\n",
      { filename: 'web1.rdp', type: 'application/x-rdp', disposition: 'attachment' }
    ]
    assert_equal expected, controller.sent
  end

  test 'other console types fall through to core' do
    ['vnc', 'spice', 'vmrc', nil, 'unknown'].each do |type|
      controller = build_controller(type: type, name: 'web1')

      assert_equal :core_console, controller.console, "#{type.inspect} falls through"
      assert_nil controller.rendered, "#{type.inspect} renders no plugin template"
      assert controller.super_called, "#{type.inspect} calls core console rendering"
    end
  end

  test 'a non-hash console falls through to core' do
    controller = build_controller(nil)
    controller.instance_variable_set(:@console, 'hyperv')

    assert_equal :core_console, controller.console
    assert_nil controller.rendered
  end

  test 'the concern is wired into Foreman controllers when the app is booted' do
    skip 'needs a booted Foreman test app' unless defined?(Foreman::Controller::ConsoleCommon)

    assert_includes Foreman::Controller::ConsoleCommon.ancestors, ForemanHyperv::ConsoleRendering
    assert_includes ComputeResourcesVmsController.ancestors, ForemanHyperv::ConsoleRendering
    assert_includes HostsController.ancestors, ForemanHyperv::ConsoleRendering
  end
end
