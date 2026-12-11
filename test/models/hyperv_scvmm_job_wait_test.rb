# frozen_string_literal: true

require 'test_helper'
require 'active_support/test_case'

# The Dynflow shell around the job wait: plan_self is what puts the RUN step
# in the plan (the BootdiskPull lesson, verbatim), the run delegates to the
# resource's finisher and closes the clients it dialed, and the humanized
# names describe the wait the operator sees in the task list.
ENV['RAILS_ENV'] = 'test'
unless defined?(FOREMAN_BOOT)
  FOREMAN_BOOT = [
    File.expand_path('../../config/environment.rb', __dir__),
    File.expand_path('../../../config/environment.rb', __dir__),
    File.expand_path('../../../../config/environment.rb', __dir__)
  ].find { |path| File.exist?(path) }
end
require FOREMAN_BOOT if FOREMAN_BOOT && !(defined?(Rails) && Rails.application)

class HypervScvmmJobWaitTest < ActiveSupport::TestCase
  SCVMM_ID = '0f9e8d7c-6b5a-4938-2c1b-0a9f8e7d6c5b'
  JOB_ID = '2f3a4b5c-6d7e-4f80-91a2-b3c4d5e6f708'

  def setup
    unless FOREMAN_BOOT || (defined?(Rails) && Rails.application)
      skip 'Needs a booted Foreman (rake test:plugins): these cover the SCVMM job wait.'
    end
    begin
      require 'mocha/minitest'
    rescue LoadError
      skip 'mocha is not available outside the Foreman bundle.'
    end
  end

  def test_plan_puts_a_run_step_in_the_plan
    action = ForemanHyperv::ScvmmJobWait.allocate
    action.expects(:plan_self).with(cr_id: 7, scvmm_id: SCVMM_ID, job_id: JOB_ID, start_after: true,
                                    interfaces: [{ mac_address_pool_id: 'pool-1' }])

    action.plan(7, SCVMM_ID, JOB_ID, true, [{ mac_address_pool_id: 'pool-1' }])
  end

  def test_plan_defaults_the_interfaces_to_the_empty_list
    action = ForemanHyperv::ScvmmJobWait.allocate
    action.expects(:plan_self).with(cr_id: 7, scvmm_id: SCVMM_ID, job_id: JOB_ID, start_after: true,
                                    interfaces: [])

    action.plan(7, SCVMM_ID, JOB_ID, true)
  end

  def test_run_delegates_to_the_resource_and_closes_the_clients
    compute = mock('compute')
    ifaces = [{ mac_address_pool_id: 'pool-1' }]
    compute.expects(:scvmm_finish_job_wait).with(SCVMM_ID, JOB_ID, start_after: true,
                                                                   interfaces: ifaces).returns(:completed)
    ::ComputeResource.expects(:unscoped).returns(mock('scope', find: compute))
    ForemanHyperv::ClientRegistry.expects(:close_all)

    action = ForemanHyperv::ScvmmJobWait.allocate
    action.stubs(:input).returns(cr_id: 7, scvmm_id: SCVMM_ID, job_id: JOB_ID, start_after: true,
                                 interfaces: ifaces)
    output = {}
    action.stubs(:output).returns(output)

    action.run

    assert_equal :completed, output[:result]
  end

  def test_the_clients_close_even_when_the_wait_raises
    compute = mock('compute')
    compute.expects(:scvmm_finish_job_wait).raises(Foreman::Exception, 'the job failed')
    ::ComputeResource.expects(:unscoped).returns(mock('scope', find: compute))
    ForemanHyperv::ClientRegistry.expects(:close_all)

    action = ForemanHyperv::ScvmmJobWait.allocate
    action.stubs(:input).returns(cr_id: 7, scvmm_id: SCVMM_ID, job_id: JOB_ID, start_after: false)
    action.stubs(:output).returns({})

    assert_raises(Foreman::Exception) { action.run }
  end

  def test_the_humanized_names_describe_the_wait
    action = ForemanHyperv::ScvmmJobWait.allocate
    action.stubs(:input).returns(cr_id: 7, job_id: JOB_ID)

    assert_match(/SCVMM/, action.humanized_name)
    assert_includes action.humanized_input, JOB_ID
    assert_includes action.humanized_input, '7'
  end
end
