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

  # The bootdisk janitor: age-only sweep of the two transfer roots. Exit 0
  # for a RESULT (removed / nothing due / dormant); only a real filesystem
  # fault raises — that is what belongs in the cron log.
  desc 'Remove age-exceeded bootdisk transfer files (served ISOs, staging sidecars and .iso.part temps)'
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

# Registered with Foreman's own cron hook (measured: foreman 5.0.1 ships
# /etc/cron.d/foreman running cron:hourly at :30, and lib/foreman/cron.rb
# documents Foreman::Cron.register as the plugin hook — each task's failure is
# rescued into one logged line, so a plugin fault cannot take the platform's
# other hourly work down). Hourly cadence plus the 4 h cap bounds a crashed
# ride's bytes at roughly five hours. The LoadError guard covers ONE case:
# plain `rake test` / `rake rubocop` on a checkout, where foreman/cron is not
# on the load path — a missing host, not a missing hook, so it is reported and
# skipped. If foreman/cron IS loaded and Foreman::Cron is not what the docs
# name, the NameError still rings at every rake load: registered-by-hope
# stays loud. The janitor test loads THIS file inside a booted Foreman.
begin
  require 'foreman/cron'
  Foreman::Cron.register(:hourly, 'foreman_hyperv:bootdisk_janitor')
rescue LoadError => e
  warn "foreman_hyperv: bootdisk janitor not registered with Foreman::Cron (#{e.class}); " \
       'the rake task itself is defined and runs when cron loads it'
end

Rake::Task[:test].enhance ['test:foreman_hyperv']
