# frozen_string_literal: true

module TestSupport
  # fog loads its requests and collection readers when the first client is
  # built. Building one opens no connection. The mocked branch loads neither,
  # so mocking is off for that one step.
  module AwakenedFog
    def self.real
      real = Fog::Hyperv::Compute::Real
      return real if real.public_method_defined?(:servers)

      was_mocking = Fog.mocking?
      Fog.unmock! if was_mocking
      begin
        Fog::Hyperv::Compute.new(hyperv_endpoint: 'http://contract.invalid:5985/wsman',
                                 hyperv_username: 'contract', hyperv_password: 'contract')
      ensure
        Fog.mock! if was_mocking
      end
      real
    end
  end
end
