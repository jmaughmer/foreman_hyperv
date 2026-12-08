# frozen_string_literal: true

# fog-hyperv 0.3 is not on rubygems yet, so the gemspec floor
# ('>= 0.3.0.pre.a', '< 0.4') resolves only against the fork's devel line.
# theforeman/actions appends this file to Foreman's bundler.d, and the
# Gemfile evaluates it, so CI and local bundles both pair with the fork.
# Delete this file when fog-hyperv 0.3 publishes.
gem 'fog-hyperv', git: 'https://github.com/jmaughmer/fog-hyperv.git', branch: 'devel'
