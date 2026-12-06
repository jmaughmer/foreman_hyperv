# frozen_string_literal: true

require 'bundler/gem_tasks'
require 'rake/testtask'

Rake::TestTask.new(:test) do |t|
  t.libs << 'test'
  t.libs << 'lib'
  t.test_files = FileList['test/**/*_test.rb']
end

desc 'Generate the gettext catalog (locale/foreman_hyperv.pot) and merge en'
# One linear recipe — extract, msgcat, header, en, move: the order is the byte-stability contract.
# rubocop:disable-next Metrics/BlockLength
task :gettext_do_extract do
  # The gettext gem's own extractor, whose built-in parsers read both Ruby
  # (_ / N_ / n_) and ERB; the old gettext/tools/popular + rbx2pot requires
  # it named died with gettext 3.1.
  require 'gettext/tools/xgettext'

  domain = 'foreman_hyperv'
  root = File.expand_path(__dir__)
  # The single version source the gemspec itself reads (Gem::Specification
  # .load answers nil once bundler owns the gem environment).
  $LOAD_PATH.unshift(File.join(root, 'lib'))
  require 'foreman_hyperv/version'
  version = ForemanHyperv::VERSION
  # One midnight-aligned stamp per run: a regeneration that only moved
  # references must not churn the header.
  stamp = "#{Time.now.utc.strftime('%Y-%m-%d')} 00:00+0000"
  bugs = 'https://github.com/ananace/foreman_hyperv/issues'

  Dir.chdir(root) do
    sources = (Dir.glob('app/**/*.{rb,erb}') + Dir.glob('lib/**/*.{rb,erb}')).sort
    # msgcat re-relativizes location comments against the OUTPUT file's
    # directory, so the merge and header pass run at the root (where the
    # sources live) and the finished catalog moves into locale/ after.
    raw = "#{domain}.raw.pot"
    pot = "#{domain}.pot"
    GetText::Tools::XGetText.run('--output', raw, *sources)
    # msgcat rewraps msgids at spaces (the raw extract breaks mid-word) and
    # sorts entries by their source file under the C locale (byte order, the
    # only collation a checkout on another machine reproduces), so the
    # catalog stays byte-stable when only line numbers move.
    system({ 'LC_ALL' => 'C' }, 'msgcat', '--force-po', '-F', '-n', '-o', pot, raw) ||
      raise('msgcat failed')
    rm_f raw

    pot_header = <<~HEADER
      msgid ""
      msgstr ""
      "Project-Id-Version: #{domain} #{version}\\n"
      "Report-Msgid-Bugs-To: #{bugs}\\n"
      "POT-Creation-Date: #{stamp}\\n"
      "MIME-Version: 1.0\\n"
      "Content-Type: text/plain; charset=UTF-8\\n"
      "Content-Transfer-Encoding: 8bit\\n"
      "nplurals=INTEGER; plural=EXPRESSION;\\n"
    HEADER
    write_header(pot, pot_header)

    # en is the plugin's own catalogue: the source sentences with empty
    # msgstr (English needs no translation), so it is the catalog rewritten
    # with the en header — structurally free of fuzzy or obsolete entries.
    en_header = pot_header
                .sub("POT-Creation-Date: #{stamp}\\n",
                     "POT-Creation-Date: #{stamp}\\n\"\n\"PO-Revision-Date: #{stamp}\\n")
                .sub('MIME-Version: 1.0',
                     "Last-Translator: FULL NAME <EMAIL@ADDRESS>\\n\"\n" \
                     "\"Language-Team: English <kde-i18n-doc@kde.org>\\n\"\n" \
                     "\"Language: en\\n\"\n\"MIME-Version: 1.0")
                .sub('nplurals=INTEGER; plural=EXPRESSION;', 'nplurals=1; plural=0;')
    en_path = "locale/en/#{domain}.po"
    mkdir_p File.dirname(en_path)
    File.write(en_path, File.read(pot))
    write_header(en_path, en_header)
    system('msgfmt', '--check', '-o', File::NULL, en_path) || raise('en catalogue fails msgfmt --check')

    mv pot, "locale/#{domain}.pot"
  end
end

# Replace everything above the first entry reference with the given header.
def write_header(path, header)
  body = File.read(path)
  cut = body.index('#:') || body.index("\nmsgid \"", 1)
  File.write(path, "#{header}\n#{body[cut..].to_s.sub(/\A\n+/, '')}")
end

desc 'Compile the catalog'
task 'locale:pack' => :gettext_do_extract

desc 'Regenerate the catalog'
task 'locale:all' => :gettext_do_extract

task :default => :test
