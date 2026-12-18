# frozen_string_literal: true

require "json"

# Check the actual observations, rejecting a truncated run or stale summary.
module RC3Report
  module_function

  def metrics(data)
    raise "empty series" if data.empty?
    data.each { |x| raise "invalid duration" unless x.is_a?(Numeric) && x.finite? && x.positive? }
    ordered = data.sort
    { "n" => ordered.size, "p50" => ordered[(ordered.size - 1) / 2],
      "p95" => ordered[(ordered.size * 0.95).ceil - 1], "max" => ordered.last }
  end

  def verify(rows)
    build, summary, final = rows.first, rows[-2], rows.last
    raise "missing build" unless build.fetch("bytes").positive? && build.fetch("build_seconds").positive?
    raise "incomplete run" unless summary.fetch("duration") >= 300
    raise "isolation" unless final["blocked"] == true && final["replay"] == true && final.fetch("same_vault_seconds").positive?
    queries = rows.select { |r| r.key?("query") }
    batches = rows.select { |r| r.key?("batch") }
    raise "unexpected record" unless rows.size == queries.size + batches.size + 3
    raise "missing queries" unless queries.size >= 200 && queries.map { |r| r["query"] } == (1..queries.size).to_a
    raise "incorrect schedule" unless batches.map { |r| r["mode"] } == %w[v18 copy copy v18 copy v18 v18 copy] * 2
    batches.each_with_index do |batch, i|
      raise "missing writes" unless batch["batch"] == i && batch.fetch("write_ms").size == 20
    end
    writes = %w[v18 copy].map do |mode|
      series = batches.select { |r| r["mode"] == mode }.flat_map { |r| r.fetch("write_ms") }
      stats = metrics(series)
      raise "writer summary mismatch" unless summary.fetch("writers").fetch(mode).fetch("write_ms") == stats
      stats["p95"]
    end
    search = metrics(queries.map { |r| r.fetch("seconds") })
    mixed = metrics(queries.select { |r| r.fetch("concurrent") }.map { |r| r.fetch("seconds") })
    peak = queries.map { |r| r.fetch("rss") }.max
    raise "search summary mismatch" unless [search, mixed, peak] == summary.values_at("search", "mixed", "rss")
    raise "invalid RSS" unless peak.positive?
    { search_budget: search["max"] <= 2 && peak <= 512,
      write_budget: writes.last <= writes.first * 1.05,
      write_change_pct: ((writes.last / writes.first - 1) * 100).round(2),
      same_vault_seconds: final.fetch("same_vault_seconds"), mixed: mixed, search: search, peak_mib: peak }
  end
end

if $PROGRAM_NAME == __FILE__
  result = RC3Report.verify(ARGF.each_line.map { |line| JSON.parse(line) })
  puts JSON.generate(result)
  exit 1 unless result[:search_budget] && result[:write_budget]
end
