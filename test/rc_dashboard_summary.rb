# frozen_string_literal: true

require "json"
samples = ARGF.each_line.select { |line| line.start_with?("{") }.map { |line| JSON.parse(line) }
raise unless samples.size == 35 * 3 * 5
samples.group_by { |row| row.values_at("route", "concurrency") }.each do |key, group|
  raise unless group.size == 35 * key.last && group.all? { |r| r["items"].positive? }
  measured = group.reject { |row| row["round"] < 5 }
  times = measured.map { |row| row["ms"] }.sort
  puts JSON.generate(route: key.first, readers: key.last, count: times.size,
    p50: times[times.size / 2 - 1], p95: times[(times.size * 0.95).ceil - 1],
    rss: measured.map { |row| row["rss"] }.max)
end
