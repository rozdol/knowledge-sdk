# frozen_string_literal: true

# Preloaded only by the synthetic benchmark in a disposable validator process.
if ENV["KG_PROBE_FILE"]
  startup = Process.clock_gettime(Process::CLOCK_MONOTONIC) - Float(ENV.fetch("KG_START"))
  require "yaml"
  require "json"
  require "fiddle"
  require_relative "validation_rss"
  module ParseProbe
    def safe_load(*args, **kw)
      start = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      value = kw.empty? ? super(*args) : super(*args, **kw)
      @elapsed = @elapsed.to_f + Process.clock_gettime(Process::CLOCK_MONOTONIC) - start
      @calls = @calls.to_i + 1
      # Shadow only. Never return cached data to the validator.
      return value unless ENV["KG_SHADOW_PARSE"]
      seen = (@seen ||= {})
      key = [args, kw]
      raise "parse discrepancy" if seen.key?(key) && seen[key] != value
      seen[key] = value
      value
    end

    def summary
      stats = { parse_ms: @elapsed * 1000, parses: @calls }
      stats[:duplicates] = @calls - @seen.size if @seen
      stats
    end
  end
  YAML.singleton_class.prepend(ParseProbe)
  at_exit do
    File.write(ENV.fetch("KG_PROBE_FILE"), JSON.generate(YAML.summary.merge(
      startup_ms: startup * 1000, child_mib: peak_mib
    )))
  end
end
