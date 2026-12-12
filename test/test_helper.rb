# frozen_string_literal: true

# The SCVMM seam's coverage gate (ADR 0003 §11.5): every gated run measures
# the model seam's line coverage and exits non-zero below the floor, because
# all thirteen pre-gate bugs hid in branches a green suite never exercised.
# fog's helper gates the same mechanism behind ENV['COVERAGE']; the plugin's
# suite has one entry point that consumes its exit code (the local-CI harness,
# then the plugin's own CI), so the meter runs unconditionally — a gate no
# gated run trips would recreate the meta-gap it exists to close.
#
# The measurement STARTS before the Foreman boot, in the harness (the local
# CI's run_plugin_suite.rb): the engine's to_prepare loads the whole seam
# during boot, and Ruby's coverage only tracks files loaded after the start
# (measured before the floor was set, not assumed). This helper owns what
# fog's helper owns — filters, targets, the floor, the exit codes — and where
# nothing could measure the seam (a boot that precedes any start), it measures
# and reports without enforcing: a floor that cannot bite is not a gate, and a
# red suite over an unmeasurable seam is worse than no floor at all.
require 'minitest'

begin
  require 'simplecov'
rescue LoadError
  # A dev-dependency gem; an environment without it (Foreman's own test boot,
  # a bare bundle) still runs the suite — loudly unmeasured, never silently.
  warn 'SCVMM coverage: simplecov not loadable — the floor is NOT enforced here'
end

if defined?(SimpleCov)
  # Captured BEFORE this file starts anything: true only where the harness
  # started coverage ahead of the boot — the one context that measures the
  # seam, and therefore the one that enforces.
  SCVMM_COVERAGE_GATE = SimpleCov.running

  begin
    require 'codecov'
    SimpleCov.formatter = SimpleCov::Formatter::Codecov
    SimpleCov.skip_token('no-coverage')
  rescue LoadError
    # The codecov formatter needs its gem (and a token); a run without it
    # still measures and still enforces the floor below.
  end

  # simplecov's own at_exit handler can fire BEFORE minitest's autorun has
  # run the suite, memoizing a load-time-only result; handing the exit to
  # Minitest.after_run keeps ONE driver, after the suite, in every entry
  # point (fog's §11.5 fix, mirrored).
  SimpleCov.external_at_exit = true

  SimpleCov.start do
    add_filter '/test/'
  end

  # The floor is the landing measurement, not a borrowed number
  # (measure-first): 96.29% over the 41 seam files, identical across two
  # shuffle seeds; 95 is that measurement rounded down to the nearest 5 —
  # the same rounding the fog side applied to its 96.25% — and it binds
  # every gated run. A narrowed run measures a slice and is not the gate
  # (fog's comment, same posture).
  SCVMM_COVERAGE_FLOOR = 95

  # The seam the gate guards: the provider's whole model layer — the
  # compute-resource class, the scvmm_* mode concerns, the bootdisk_*,
  # cluster_*, vm_* machinery, and the host/seam concerns under
  # concerns/foreman_hyperv. That surface is where the pre-gate bug arc
  # lived; app/lib and the fog_extensions concerns sit outside it (a
  # follow-up surface, reported, not folded in silently). Filenames arrive
  # absolute; the sub below reduces them to the app/models root the way
  # fog's reduces lib/.
  SCVMM_TARGETS = %r{\A(foreman_hyperv|concerns/foreman_hyperv)/[^/]+\.rb\z}

  Minitest.after_run do
    result = SimpleCov.result
    files = result.files.select { |file| file.filename.sub(%r{\A.*/app/models/}, '').match?(SCVMM_TARGETS) }
    if files.empty?
      if SCVMM_COVERAGE_GATE
        puts 'no SCVMM coverage files measured'
        exit(1)
      else
        warn 'SCVMM coverage: no seam files measured — floor not enforced where the seam preloads'
        next
      end
    end
    relevant = files.sum { |file| file.lines_of_code.to_i }
    covered = files.sum { |file| file.lines.count(&:covered?) }
    percent = relevant.zero? ? 0.0 : (covered * 100.0 / relevant)
    files.sort_by(&:filename).each do |file|
      puts "SCVMM coverage: #{file.covered_percent.to_f.round(2)}%  #{file.filename.sub(%r{\A.*/app/models/}, '')}"
    end
    if percent < SCVMM_COVERAGE_FLOOR
      puts "SCVMM coverage floor: #{percent.round(2)}% is BELOW the #{SCVMM_COVERAGE_FLOOR}% floor"
      exit(1) if SCVMM_COVERAGE_GATE
    else
      puts format('SCVMM coverage floor: %<pct>.2f%% over %<n>d files — at or above the %<floor>d%% floor',
                  pct: percent, n: files.size, floor: SCVMM_COVERAGE_FLOOR)
    end
    begin
      result.format!
    rescue SystemCallError => e
      warn "SCVMM coverage report not written (#{e.message}) — the floor line above is the gate"
    end
  end
end

$LOAD_PATH.unshift File.expand_path('../lib', __dir__)
require 'foreman_hyperv'

require 'minitest/autorun'
