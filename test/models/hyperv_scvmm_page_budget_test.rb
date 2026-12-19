# frozen_string_literal: true

require 'test_helper'
require 'active_support/test_case'
require_relative '../support/scvmm_lifecycle_double'
require_relative '../support/fake_cache_store'
require_relative '../support/winrm_budget_helper'

# How many calls to SCVMM the host pages make. The limits are in
# winrm_budget_helper.rb; "warm" means the fabric is already cached.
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

class HypervScvmmPageBudgetTest < ActiveSupport::TestCase
  include WinRmBudgetHelper

  VM_GUID = '6cc7ff7b-2d34-4b52-8f97-5f0fef77e04e'
  SCVMM_ID = '0f9e8d7c-6b5a-4938-2c1b-0a9f8e7d6c5b'
  ADAPTER_ID = '3a4b5c6d-7e8f-4091-a2b3-c4d5e6f70819'
  MACHINE = { id: VM_GUID, scvmm_id: SCVMM_ID, name: 'vm-1', state: :Off, generation: :UEFI, notes: 'old' }.freeze
  # Every fabric list the two host forms read.
  FORM_LISTS = %i[
    scvmm_clouds scvmm_host_groups scvmm_hosts scvmm_clusters scvmm_vm_templates scvmm_hardware_profiles
    scvmm_storage_classifications bootdisk_storage_choices scvmm_vm_networks scvmm_vm_subnets
    scvmm_logical_switches scvmm_port_classifications scvmm_mac_pools scvmm_ip_pools
  ].freeze

  class PageServer < TestSupport::ScvmmLifecycleServerDouble
    def initialize(row, fog)
      super(row)
      @fog = fog
    end

    # Like the real model: the first call reads, later ones answer from memory.
    def load_display_summary!
      @load_display_summary ||= @fog.get_scvmm_vm_display_summary(id: id, scvmm_id: scvmm_id)
      true
    end

    def attributes
      row
    end

    def hard_drives
      []
    end
    alias interfaces hard_drives

    def foreman_firmware_type
      'uefi'
    end

    def tpm_enabled; end
  end

  class PageFog < TestSupport::ScvmmLifecycleFogDouble
    Servers = Struct.new(:fog) do
      def new(row)
        PageServer.new(row, fog)
      end
    end

    def servers
      Servers.new(self)
    end

    alias recorded_shells calls

    def recorded_wql
      []
    end
  end

  class PageCache < TestSupport::FakeCacheStore
    def cache_scope
      'pages'
    end
  end

  def setup
    unless FOREMAN_BOOT || (defined?(Rails) && Rails.application)
      skip 'Needs a booted Foreman (rake test:plugins): these count the calls of the SCVMM pages.'
    end
    begin
      require 'mocha/minitest'
    rescue LoadError
      skip 'mocha is not available outside the Foreman bundle.'
    end
    @cache = PageCache.new
    @fog = PageFog.new(
      get_scvmm_vm: { VM_GUID => MACHINE }, set_scvmm_vm: { id: VM_GUID },
      get_scvmm_vm_display_summary: { network_adapters: [{ id: ADAPTER_ID }], hard_drives: [] },
      get_scvmm_fabric: Fog::Hyperv::Utils::Scvmm::SECTIONS.to_h { |section| [section, []] }
    )
  end

  # Each page view is a new request, so it gets a new resource. Only the cache is shared.
  def page
    cr = ForemanHyperv::Hyperv.new(name: 'scvmm-cr', url: 'http://vmm.example:5985/wsman', user: 'u', password: 'p')
    cr.hyperv_management_mode = 'scvmm'
    cr.stubs(:client).returns(@fog)
    cr.stubs(:scvmm_fabric_cache).returns(@cache)
    cr
  end

  def open_new_host
    cr = page
    FORM_LISTS.each { |list| cr.public_send(list) }
  end

  def open_edit_host
    cr = page
    cr.vm_compute_attributes_for(VM_GUID)
    FORM_LISTS.each { |list| cr.public_send(list) }
  end

  def test_the_new_host_form
    assert_max_winrm_calls(@fog, **BUDGETS[:scvmm_new_host_cold]) { open_new_host }
    assert_equal 1, @fog.call_count(:get_scvmm_fabric), 'the form must read the fabric, or this test counts nothing'
    assert_max_winrm_calls(@fog, **BUDGETS[:scvmm_new_host_warm]) { open_new_host }
  end

  def test_the_edit_host_form
    assert_max_winrm_calls(@fog, **BUDGETS[:scvmm_edit_host_cold]) { open_edit_host }
    assert_equal 1, @fog.call_count(:get_scvmm_vm_display_summary)
    assert_max_winrm_calls(@fog, **BUDGETS[:scvmm_edit_host_warm]) { open_edit_host }
  end

  # Foreman reads the machine once to compare it with the form, then saves.
  def test_a_save_that_changes_a_setting_and_an_adapter
    form = { 'notes' => 'new',
             'interfaces_attributes' => { '0' => { 'id' => '5', '_destroy' => '1',
                                                   'compute_attributes' => { 'identity' => ADAPTER_ID } } } }

    assert_max_winrm_calls(@fog, **BUDGETS[:scvmm_save_every_kind]) do
      cr = page
      assert cr.update_required?(cr.vm_compute_attributes_for(VM_GUID), form)
      cr.save_vm(VM_GUID, form)
    end
    assert_equal [1, 1], [@fog.call_count(:set_scvmm_vm), @fog.call_count(:edit_scvmm_vm_devices)]
  end
end
