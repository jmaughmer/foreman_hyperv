# frozen_string_literal: true

require 'test_helper'

ENV['RAILS_ENV'] = 'test'
unless defined?(FOREMAN_BOOT)
  FOREMAN_BOOT = [
    File.expand_path('../../config/environment.rb', __dir__),
    File.expand_path('../../../config/environment.rb', __dir__),
    File.expand_path('../../../../config/environment.rb', __dir__)
  ].find { |path| File.exist?(path) }
end
require FOREMAN_BOOT if FOREMAN_BOOT && !(defined?(Rails) && Rails.application)

require 'fog/hyperv' if FOREMAN_BOOT || (defined?(Rails) && Rails.application)

# Foreman's interface API on a Hyper-V host: which calls go through the host.
class InterfacesControllerHypervTest < ActiveSupport::TestCase
  MAC = '00:16:d3:cc:00:2b'

  def setup
    unless FOREMAN_BOOT || (defined?(Rails) && Rails.application)
      skip 'Needs a booted Foreman (rake test:plugins): the module lives on core\'s API controller.'
    end
    begin
      require 'mocha/minitest'
    rescue LoadError
      skip 'mocha is not available outside the Foreman test bundle.'
    end
    @host = Host::Managed.new(name: 'web01.example.com')
    @nic = Nic::Managed.new(mac: '00:16:d3:cc:00:1a')
    @nic.id = 7
    # An unsaved row would answer new_record? true, so the module's
    # find(&:new_record?) would mistake it for the freshly added one.
    @nic.stubs(:new_record?).returns(false)
    @nic.stubs(:host).returns(@host)
    @host.stubs(:hyperv_interface_call?).returns(true)
    @host.stubs(:authorized?).returns(true)
    @host.stubs(:hyperv_adapter_id).returns(nil)
    @host.stubs(:interfaces).returns([@nic])
    @controller = Api::V2::InterfacesController.new
    @controller.instance_variable_set(:@interface, @nic)
    @controller.instance_variable_set(:@nested_obj, @host)
  end

  def params(row)
    @controller.stubs(:nic_interface_params).returns(row.with_indifferent_access)
  end

  def expect_host_save(row, answer: true)
    @host.expects(:attributes=).with do |sent|
      sent == { 'compute_attributes' => {}, 'interfaces_attributes' => { '0' => row } }
    end
    @host.expects(:save).returns(answer)
    @controller.expects(:process_response).with(answer)
  end

  def test_the_module_is_prepended_to_the_core_controller
    chain = Api::V2::InterfacesController.ancestors

    assert_operator chain.index(Api::V2::InterfacesControllerHyperv), :<, chain.index(Api::V2::InterfacesController)
  end

  def test_a_removal_goes_through_the_host
    expect_host_save({ 'id' => 7, '_destroy' => true })
    @nic.expects(:destroy).never

    @controller.destroy
  end

  def test_an_update_goes_through_the_host
    params('mac' => MAC)
    expect_host_save({ 'mac' => MAC, 'id' => 7 })
    @nic.expects(:update).never

    @controller.update
  end

  # The nested block keeps the DNS name of the row from naming the adapter.
  def test_a_new_interface_goes_through_the_host_and_is_the_answer
    added = Nic::Managed.new(mac: MAC)
    @host.stubs(:interfaces).returns([@nic, added])
    params('mac' => MAC, 'name' => 'web01-b.example.com')
    expect_host_save({ 'mac' => MAC, 'name' => 'web01-b.example.com', 'compute_attributes' => {} })

    @controller.create

    assert_same added, @controller.instance_variable_get(:@interface)
  end

  def test_an_adapter_that_the_machine_already_has_is_linked_and_not_added
    @host.stubs(:hyperv_adapter_id).with(MAC).returns('a-5')
    @host.expects(:save).never
    linked = stub('linked', save: true)
    @host.stubs(:interfaces).returns(stub('interfaces').tap do |list|
      list.expects(:new).with { |row| row['compute_attributes'] == { 'identity' => 'a-5' } }.returns(linked)
    end)
    params('mac' => MAC)
    @controller.expects(:process_response).with(true)

    @controller.create
  end

  def test_other_calls_stay_with_core
    @host.stubs(:hyperv_interface_call?).returns(false)
    @host.expects(:save).never
    params('ip' => '192.0.2.7')
    @nic.expects(:update).with({ 'ip' => '192.0.2.7' }).returns(true)
    @nic.expects(:destroy).returns(true)
    @controller.expects(:process_response).with(true).twice

    @controller.update
    @controller.destroy
  end

  def test_a_refusal_of_the_machine_is_shown_on_the_interface
    expect_host_save({ 'id' => 7, '_destroy' => true }, answer: false)
    @host.errors.add(:base, 'Stop the virtual machine first')

    @controller.destroy

    assert_equal ['Stop the virtual machine first'], @nic.errors.full_messages
  end

  def test_a_user_who_may_not_edit_the_host_changes_nothing
    @host.stubs(:authorized?).with(:edit_hosts).returns(false)
    @host.expects(:save).never
    @controller.expects(:deny_access)

    @controller.destroy
  end
end
