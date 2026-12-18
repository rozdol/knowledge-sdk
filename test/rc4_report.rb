# frozen_string_literal: true

require "json"

# Read the entire run, including cold samples. Reject incomplete evidence.
data = ARGF.read
records = begin
  JSON.parse(data).fetch(ENV.fetch("KG_RC4_SERIES", "soak"))
rescue JSON::ParserError
  data.lines.map { |line| JSON.parse(line) }
end
count = ENV["KG_RC5_LONG"] == "1" ? 240 : 100
raise "wrong sample count" unless records.size == count + 2
build = records.shift
summary = records.pop
raise "wrong corpus" unless build.fetch("notes") == 100_000 && build.fetch("build").positive?
raise "incomplete run" unless summary.values_at("writes", "blocked") == [count, count]
raise "order" unless records.map { |r| r.fetch("i") } == (0...count).to_a
timings = %w[write search admission validation prepare verify commit].map do |k|
  values = records.map { |r| r.fetch(k) }.sort
  raise k unless values.first > 0 && values.last.to_f.finite?
  [k, values.values_at(count / 2 - 1, (count * 0.95).ceil - 1, count - 1)]
end.to_h
raise "summary mismatch" unless summary.fetch("timings") == timings
raise "clock" unless summary.fetch("duration") >= records.sum { |r| r.fetch("write") }
records.each do |r|
  raise "invalid phase" unless r.fetch("write") >= r.fetch("admission") + r.fetch("validation") + r.fetch("commit")
  raise "invalid validation" unless r.fetch("validation") >= r.fetch("prepare") + r.fetch("verify")
  raise "missing memory" unless r.fetch("rss").positive? && r.fetch("live").positive?
end
peaks = ([build] + records + [summary]).map { |r| r.fetch("peak") }
raise "invalid peak" unless peaks == peaks.sort && peaks.first.positive?
windows = records.each_slice(20).map do |group|
  %w[rss live write].map { |k| group.map { |r| r[k] }.sort[9] }
end
puts JSON.pretty_generate(timings: timings, median_rss_live_write: windows, peak: peaks.last)
abort "write P95" unless timings["write"][1] < 2
abort "search max" unless timings["search"].last <= 2
abort "peak RSS" unless peaks.last <= 512
