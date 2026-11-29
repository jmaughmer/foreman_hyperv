# frozen_string_literal: true

lib = File.expand_path('lib', __dir__)
$LOAD_PATH.unshift(lib) unless $LOAD_PATH.include?(lib)
require 'foreman_hyperv/version'

Gem::Specification.new do |spec|
  spec.name          = 'foreman_hyperv'
  spec.version       = ForemanHyperv::VERSION
  spec.authors       = ['Alexander Olofsson']
  spec.email         = ['alexander.olofsson@liu.se']

  spec.summary       = 'Hyper-V as a Compute Resource for Foreman'
  spec.description   = 'Hyper-V as a Compute Resource for Foreman'
  spec.homepage      = 'https://github.com/ananace/foreman_hyperv'
  spec.license       = 'GPL-3.0'

  spec.files         = Dir['{app,config,docs,lib,locale}/**/*'] + %w[LICENSE.txt Rakefile README.md]
  spec.require_paths = ['lib']

  spec.required_ruby_version = '>= 3.0'

  # Pre-release floor for 0.3.x lab builds; switch to '~> 0.3' for the final release PR.
  spec.add_dependency 'fog-hyperv', '>= 0.3.0.pre'

  spec.add_development_dependency 'bundler'
  spec.add_development_dependency 'minitest'
  spec.add_development_dependency 'rake'
  spec.add_development_dependency 'rubocop'
  spec.add_development_dependency 'rubocop-rails'
end
