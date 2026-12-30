# frozen_string_literal: true

require 'rake/testtask'

namespace :test do
  desc 'Test ForemanHyperv'
  Rake::TestTask.new :foreman_hyperv do |t|
    test_dir = File.join(__dir__, '../..', 'test')
    t.libs << ['test', test_dir]
    t.pattern = "#{test_dir}/**/*_test.rb"
    t.verbose = true
    t.warning = false
  end
end

namespace :foreman_hyperv do
  task :rubocop => :environment do
    require 'rubocop/rake_task'
    RuboCop::RakeTask.new :rubocop_foreman_hyperv do |task|
      task.patterns = [
        '/app/**/*.rb',
        '/lib/**/*.rb',
        '/test/**/*.rb'
      ].map { |p| "#{ForemanHyperv::Engine.root}#{p}" }
    end
    Rake::Task['rubocop_foreman_hyperv'].invoke
  rescue LoadError
    puts 'Rubocop not loaded'
  end

  # Age-only sweep of the bootdisk transfer roots; exit 0 for any result.
  desc 'Remove age-exceeded bootdisk transfer files (served ISOs, legacy JSON receipts and .iso.part temps)'
  task bootdisk_janitor: :environment do
    counts = ForemanHyperv::BootdiskTransfer.sweep
    if counts.nil?
      puts 'foreman_hyperv:bootdisk_janitor: hyperv_bootdisk_pull_root/staging_root are not ' \
           'configured — bootdisk is dormant, nothing to sweep.'
    else
      puts format('foreman_hyperv:bootdisk_janitor: removed %<s>d served ISO(s), %<t>d staging file(s).',
                  s: counts[:served], t: counts[:staging])
    end
  end
end

# Register with Foreman's cron hook (hourly); guarded for bare-rake checkouts.
begin
  require 'foreman/cron'
  Foreman::Cron.register(:hourly, 'foreman_hyperv:bootdisk_janitor')
rescue LoadError => e
  warn "foreman_hyperv: bootdisk janitor not registered with Foreman::Cron (#{e.class}); " \
       'the rake task itself is defined and runs when cron loads it'
end

Rake::Task[:test].enhance ['test:foreman_hyperv']
