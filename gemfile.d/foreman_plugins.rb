# frozen_string_literal: true

# foreman-tasks and foreman_bootdisk refuse to boot on a Foreman older than
# they support, but their gemspecs do not say so, and Bundler then picks the
# newest release. theforeman/actions appends this file to Foreman's bundler.d,
# where the working directory is the Foreman checkout.
if File.exist?('bundler.d') && File.exist?('VERSION') &&
   Gem::Version.new(File.read('VERSION').strip[/\A[\d.]+\d/]) < Gem::Version.new('5.0')
  gem 'foreman-tasks', '< 13'
  gem 'foreman_bootdisk', '< 25'
end
