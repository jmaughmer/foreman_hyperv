# frozen_string_literal: true

source 'https://rubygems.org'

# Specify your gem's dependencies in foreman_hyperv.gemspec
gemspec

# Pre-release pins shared with Foreman's bundler.d (see gemfile.d/).
Dir[File.join(__dir__, 'gemfile.d', '*.rb')].each { |f| eval_gemfile(f) }
