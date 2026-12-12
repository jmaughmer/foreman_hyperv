# frozen_string_literal: true

require 'test_helper'

# The gemspec is the deployment contract, and its bounds decide what a bare
# Foreman can boot, what fog a deploy resolves, and what the gem ships:
# BootdiskPull < ::Actions::Base is eager-loaded, so an undeclared
# foreman-tasks is a NameError at boot; the fog bound must accept the lab's
# SHA prereleases and refuse both the 0.2.x era and any future 1.x; and the
# addressing-boundary doc must ride spec.files for the README link to resolve
# in a gem install. These pin what the constraints ACCEPT and REFUSE, not the
# version numbers — the numbers move, the shapes are the contract.
class GemspecDependenciesTest < ActiveSupport::TestCase
  # The tree under test is the one Rails loaded: the gem root when installed,
  # the archived root when the harness shadows the gem with a ref, the repo
  # when run from a checkout. A path relative to the test file only holds in
  # the last one.
  GEMSPEC_PATH =
    if defined?(ForemanHyperv::Engine) && ForemanHyperv::Engine.respond_to?(:root) && ForemanHyperv::Engine.root
      File.join(ForemanHyperv::Engine.root.to_s, 'foreman_hyperv.gemspec')
    else
      File.expand_path('../../foreman_hyperv.gemspec', __dir__)
    end
  GEMSPEC = Gem::Specification.load(GEMSPEC_PATH)

  def dependency(name)
    GEMSPEC.dependencies.find { |d| d.name == name }
  end

  test 'the eager-loaded action dependency is declared: an undeclared foreman-tasks is a boot NameError' do
    refute_nil dependency('foreman-tasks'),
               'BootdiskPull < ::Actions::Base sits in an eager-loaded path; production eager load ' \
               'evaluates the superclass reference before any provider is touched'
  end

  test 'the light-mode ISO dependency is declared' do
    refute_nil dependency('foreman_bootdisk'),
               'the light boot-disk path renders through ForemanBootdisk::ISOGenerator'
  end

  test 'the fog bound accepts the lab prereleases and refuses the eras before and after' do
    requirement = dependency('fog-hyperv').requirement

    assert requirement.satisfied_by?(Gem::Version.new('0.3.0.pre.a1b2c3d')),
           'the lab serves SHA prereleases; a bound that refuses them unresolves every deploy'
    assert requirement.satisfied_by?(Gem::Version.new('0.3.0.pre.a0d94d1c')),
           'a sha led by 0 canonicalizes to a lone 0 segment; an over-tight floor refuses it ' \
           'and foreman will not boot on the conflict'
    assert requirement.satisfied_by?(Gem::Version.new('0.3.0.pre.a0a0b123')),
           'the hex suffix splits at digit/letter boundaries; an over-tight floor loses to the ' \
           'mixed-corner sha and foreman refuses to boot on the conflict'
    assert requirement.satisfied_by?(Gem::Version.new('0.3.0'))
    refute requirement.satisfied_by?(Gem::Version.new('0.2.2')), 'the 0.2.x era lacks the contract these fixes ride'
    refute requirement.satisfied_by?(Gem::Version.new('0.4.0'))
    refute requirement.satisfied_by?(Gem::Version.new('1.0.0')), 'an unbounded fog would one day resolve a 1.x'
  end

  test 'the gem ships the addressing-boundary doc' do
    doc = File.join(File.dirname(GEMSPEC_PATH), 'docs', 'scvmm-addressing-boundary.md')

    assert_includes GEMSPEC.files, 'docs/scvmm-addressing-boundary.md',
                    'the doc rides spec.files by name alone; without it a gem install ' \
                    'ships no boundary record and the README link resolves nowhere'
    assert_path_exists doc
    content = File.read(doc)
    assert_includes content, 'README.md',
                    'a gem-shipped doc names the shipped file by its gem path; ' \
                    '"This README" resolves only inside a checkout'
    refute_includes content, '../',
                    'a sibling-repo path in a gem-shipped doc resolves nowhere for an installer'
  end
end
