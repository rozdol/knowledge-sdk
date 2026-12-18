# frozen_string_literal: true

require "open3"
require "json"

# Balanced order, same seed and one concurrent reader in every run.
groups = Hash.new { |hash, mode| hash[mode] = [] }
rounds = Integer(ENV.fetch("KG_ABBA_ROUNDS", "1"))
raise unless rounds.between?(1, 5)
(%w[v18 copy copy v18] * rounds).each do |mode|
  sdk = mode == "v18" ? ENV.fetch("KG_BASELINE") : File.expand_path("..", __dir__)
  out, err, status = Open3.capture3({"KG_TIMING_SAMPLES" => "1", "KG_VALIDATION_COPY" => mode},
    RbConfig.ruby, "-I#{sdk}/lib", File.join(__dir__, "validation_benchmark.rb"), "--worker", mode)
  abort err unless status.success?
  groups[mode].concat(JSON.parse(out))
end
groups.each do |mode, rows|
  tail = rows.sort_by { |row| row.fetch("write_ms") }.last(3)
  stats = %w[write_ms validator_ms outside_validator_ms startup_ms prepare_ms commit_ms read_ms].map do |k|
    ordered = rows.map { |row| row.fetch(k) }.sort
    [k, [ordered[ordered.length / 2 - 1], ordered[(ordered.length * 0.95).ceil - 1], tail.sum { |row| row.fetch(k) } / tail.size].map { |v| v.round(2) }]
  end.to_h
  puts JSON.generate(mode: mode, n: rows.size, p50_p95_slowest_three_mean: stats)
end
