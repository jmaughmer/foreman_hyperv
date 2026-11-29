# frozen_string_literal: true

require 'bundler/gem_tasks'
require 'rake/testtask'

Rake::TestTask.new(:test) do |t|
  t.libs << 'test'
  t.libs << 'lib'
  t.test_files = FileList['test/**/*_test.rb']
end

desc 'Generate the gettext catalog (locale/foreman_hyperv.pot)'
task :gettext_do_extract do
  require 'gettext'
  require 'gettext/tools/popular'
  require 'gettext/tools/rbx2pot'
  require 'gettext_i18n_rails/task'

  locale_base = File.expand_path('locale', __dir__)
  gettext_files = [
    'app/**/*.rb', 'app/**/*.erb', 'app/**/*.haml',
    'lib/**/*.rb', 'lib/**/*.erb', 'lib/**/*.haml',
  ]
  gettext_ignored_files = %w[vendor/**/*.rb db/**/*.rb test/**/*.rb]
  domain = 'foreman_hyperv'
  gettext_marked_keywords = %w[_:1_ n_:1,2_ N_:1_ N_:1,2_]

  GetText::Task.new do |t|
    t.files = gettext_files.map { |glob| Dir.glob(File.join(locale_base, '..', glob)) }.flatten
    t.files -= gettext_ignored_files.map { |glob| Dir.glob(File.join(locale_base, '..', glob)) }.flatten
    t.po_name = domain
    t.pot_file = File.join(locale_base, "#{domain}.pot")
    t.po_file = File.join(locale_base, "#{domain}.po")
    t.marked_keyword = gettext_marked_keywords
    t.msgid_bug_address = 'https://github.com/maughynya/fog-hyperv/issues'
  end
  Rake::Task['gettext:find'].invoke
  Rake::Task['gettext:work'].invoke
  # The generator stamps its own tool version into the header; the catalog's
  # content is what the regeneration is about, the churn line is not.
  pot_path = File.join(locale_base, "#{domain}.pot")
  pot = File.read(pot_path)
  File.write(pot_path, pot.sub(/^"PO-Revision-Date: .*$\n/m, ''))
end

desc 'Compile the catalog'
task 'locale:pack' => :gettext_do_extract

desc 'Regenerate the catalog'
task 'locale:all' => ['gettext_do_extract', 'locale:pack']

task :default => :test
