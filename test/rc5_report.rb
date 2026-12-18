# frozen_string_literal: true

require "json"
require "rbconfig"

path = ARGV.fetch(0)
data = JSON.parse(File.read(path))
raise "wrong version" unless data.fetch("version") == "18.1.0.rc5"
raise "soak" unless system({ "KG_RC5_LONG" => "1", "KG_RC4_SERIES" => "soak" },
  RbConfig.ruby, File.join(__dir__, "rc4_report.rb"), path)

rows = data.fetch("dashboard_ms")
routes = %w[contacts?q=Synthetic&limit=25 captures?limit=25 contacts/top?as_of=2026-10-25]
raise "unexpected number of responses" unless rows.size == 525
times = data.fetch("soak")[1...-1].map { |r| r.fetch("at") }
raise "invalid timeline" unless times.each_cons(2).all? { |a, b| a < b }
raise "no mixed load" unless rows.all? do |r|
  r.fetch("at") - r.fetch("ms") / 1000.0 >= times.first && r.fetch("at") <= times.last
end
failed = []
[1, 4].product(routes).each do |readers, route|
  samples = rows.select { |r| r.values_at("route", "concurrency") == [route, readers] }
  raise "missing responses" unless samples.map { |r| r["round"] }.sort == (0...35).flat_map { |i| [i] * readers }
  samples.each do |r|
    raise "bad response" unless r.fetch("items").positive? && r.fetch("bytes").between?(1, 1048576)
    raise "missing memory" unless r.fetch("resident").positive? && r.fetch("initial_rss").positive?
    raise "bad timer" unless r.fetch("ms").positive?
  end
  growth = samples.map { |r| r["resident"] - r["initial_rss"] }.max
  values = samples.select { |r| r["round"] >= 5 }.map { |r| r["ms"] }.sort
  p95 = values[(values.length * 0.95).ceil - 1]
  puts JSON.generate(route: route, readers: readers, n: values.length,
    p95_ms: p95, rss_growth_mib: [growth, 0].max.round(1))
  failed << [route, readers] if growth > 128 || p95 > (route.include?("/top") ? 2000 : 1000)
end
comparison = data.fetch("comparison")
v18, rc = %w[v18 copy].map do |mode|
  samples = comparison.select { |r| r["mode"] == mode }.flat_map { |r| r.fetch("write_ms") }.sort
  raise "incomplete comparison" unless samples.size == 160 && samples.first.positive?
  samples[151]
end
puts JSON.generate(v18_ms: v18, rc5_ms: rc)
failed << "relative write" if rc > 1.05 * v18
abort "performance limits exceeded: #{failed.inspect}" unless failed.empty?
puts "Performance sample passed. External recovery and operator review still required."
