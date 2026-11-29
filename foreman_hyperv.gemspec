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

  spec.files         = Dir['{app,config,db,docs,lib,locale}/**/*'] + %w[LICENSE.txt Rakefile README.md]
  spec.require_paths = ['lib']

  spec.required_ruby_version = '>= 3.0'

  # N1: the fork's 0.3 line is the capability floor. Written as a pre-release
  # bound on purpose: RubyGems/Bundler refuse pre-release versions for any
  # requirement that does not itself name one, so `~> 0.3` could not load the
  # `0.3.0.pre.<sha>` lab gems (measured: RPM boot died in BundlerExt with
  # "conflicts with fog-hyperv (~> 0.3)"). `>= 0.3.0.pre` still excludes every
  # published 0.2.x and stays correct once 0.3.0 ships.
  spec.add_dependency 'fog-hyperv', '>= 0.3.0.pre'
  spec.add_dependency 'logging', '~> 2'

  spec.add_development_dependency 'bundler'
  spec.add_development_dependency 'minitest'
  spec.add_development_dependency 'rake'
  spec.add_development_dependency 'rubocop'
  spec.add_development_dependency 'rubocop-rails'
end
