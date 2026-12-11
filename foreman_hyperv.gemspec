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

  spec.files         = Dir['{app,config,lib,locale}/**/*'] + %w[LICENSE.txt Rakefile README.md]
  spec.require_paths = ['lib']

  spec.required_ruby_version = '>= 3.0'

  # Pre-release floor for 0.3.x lab builds; switch to '~> 0.3' for the final release PR.
  # The floor must be prerelease-aware AND sort at-or-below every '0.3.0.pre.a<sha>' tag:
  # canonical segments split the hex suffix at digit/letter boundaries, so an 'a'-ending
  # floor loses to a sha led by 0 (its lone 0 segment ties the floor's padding, then the
  # next letter segment beats it — measured, foreman refused to boot on it). 'a0a' is the
  # minimal robust bound: 'a' is the least letter, '0' the least digit. '< 0.4' keeps 1.x
  # out; the bundler.d pin names the exact version loaded.
  spec.add_dependency 'fog-hyperv', '>= 0.3.0.pre.a0a', '< 0.4'

  # BootdiskPull < ::Actions::Base is eager-loaded, so a Foreman without
  # foreman-tasks dies at boot (NameError on Actions); the light-mode ISO path
  # needs foreman_bootdisk's generator. The floors are what the plugin's API
  # use requires — Foreman core pins neither (deployment-level gems), and the
  # seam suites pin foreman_bootdisk 24.1.0 as the verified surface.
  spec.add_dependency 'foreman_bootdisk', '>= 22.0'
  spec.add_dependency 'foreman-tasks', '>= 11.0'

  spec.add_development_dependency 'bundler'
  spec.add_development_dependency 'minitest'
  spec.add_development_dependency 'rake'
  # Pinned to the verified minor: `# rubocop:disable-next` is statement-scoped
  # only on rubocop >= 1.90, and NewCops: enable makes the cop set version-sensitive.
  spec.add_development_dependency 'rubocop', '~> 1.93.0'
  spec.add_development_dependency 'rubocop-rails', '~> 2.38.0'
end
