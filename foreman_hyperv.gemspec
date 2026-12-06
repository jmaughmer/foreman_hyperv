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
  # Interim floor: 0.3.x is not published to rubygems yet, and the lab serves
  # letter-led SHA prereleases ('0.3.0.pre.a<sha>') that a bare '~> 0.3' would
  # refuse — RubyGems matches a prerelease only to a requirement that names one.
  # The '< 0.4' bound keeps a future 1.x from resolving; the release PR swaps
  # this for the plain '~> 0.3' the versioning rule describes.
  spec.add_dependency 'fog-hyperv', '>= 0.3.0.pre.a', '< 0.4'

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
