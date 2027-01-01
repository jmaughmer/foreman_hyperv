# frozen_string_literal: true

source 'https://rubygems.org'

# Specify your gem's dependencies in foreman_hyperv.gemspec
gemspec

# The lint pins live here, not in the gemspec: Foreman's Gemfile evaluates the
# gemspec with its development dependencies, and its theforeman-rubocop needs
# rubocop-rails ~> 2.12.4, so pins there make Foreman's bundle unresolvable.
# Pinned to the verified minor: `# rubocop:disable-next` is statement-scoped
# only on rubocop >= 1.90, and NewCops: enable makes the cop set version-sensitive.
gem 'rubocop', '~> 1.93.0'
gem 'rubocop-rails', '~> 2.38.0'

# Pre-release pins shared with Foreman's bundler.d (see gemfile.d/).
Dir[File.join(__dir__, 'gemfile.d', '*.rb')].each { |f| eval_gemfile(f) }
