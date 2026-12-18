# frozen_string_literal: true

require "json"

# Use all queries, not just the samples colliding with a write.
module RC6Report
  module_function

  def stats(rows, key)
    sorted = rows.map { |r| r.fetch(key) }.sort
    raise key unless sorted.first > 0 && sorted.last.to_f.finite?
    sorted.values_at((sorted.size - 1) / 2, (sorted.size * 0.95).ceil - 1, -1)
  end

  def summarize(records, sustained:)
    build, summary = records.first, records.last
    raise "corpus" unless build.fetch("notes") == 100_000 && build.fetch("immutable") == true
    rows = records[1...-1]
    duration = summary.fetch("duration")
    raise "incomplete" unless summary.values_at("writes", "blocked", "queries") == [240, 240, rows.length]
    raise "duration" if sustained && duration < 7200
    raise "missing timer" unless rows.last.fetch("elapsed") <= duration && duration - rows.last["elapsed"] < 5
    raise "short run" if sustained && rows.last["elapsed"] < 7200
    last = gap = 0
    rows.each_with_index do |row, i|
      raise "sequence" unless row.fetch("seq") == i + 1
      delta = row.fetch("elapsed") - last
      raise "time" unless delta.positive? && delta + 0.001 >= row.fetch("search")
      raise "pause" if delta > 10
      gap = [gap, delta].max
      last = row["elapsed"]
      raise "memory" unless %w[pages live rss].all? { |key| row.fetch(key).positive? }
      raise "diagnostic GC" if row.key?("post_gc_live")
    end
    writes = rows.select { |r| r.key?("write") }
    raise "writes" unless writes.map { |r| r.fetch("i") } == (0...240).to_a
    raise "burst" unless sustained || rows.length == 240
    writes.each do |r|
      raise "clock discontinuity" if (r.fetch("at") - build.fetch("at") - r.fetch("elapsed")).abs > 5
      raise "schedule" if sustained && !(0...10).cover?(r.fetch("elapsed") - r["i"] * 30)
      raise "write phases" if r.fetch("write") < r.fetch("admission") + r.fetch("validation") + r.fetch("commit")
      raise "validation" if r.fetch("validation") < r.fetch("prepare") + r.fetch("verify")
    end
    %w[write search admission validation prepare verify commit].each do |key|
      raise "summary" unless stats(writes, key) == summary.fetch("timings").fetch(key)
    end
    peaks = records.map { |r| r.fetch("peak") }
    raise "peak" unless peaks == peaks.sort && peaks.first.positive?
    windows = rows.group_by { |r| [r["elapsed"].div(900), 7].min }.map do |k, group|
      { window: k, count: group.size, rss: stats(group, "rss")[0], pages: stats(group, "pages")[0],
        live: stats(group, "live")[0], search: stats(group, "search") }
    end
    raise "missing interval" if sustained && windows.size != 8
    search = stats(rows, "search")
    write = stats(writes, "write")
    failures = []
    failures << "write" unless write[1] < 2
    failures << "search" if search.last > 2
    failures << "RSS" if peaks.last > 512
    { seconds: duration, n: rows.length, gap: gap, search: search, write: write, peak: peaks.last,
      slow: writes.count { |r| r["write"] >= 2 }, windows: windows, failures: failures }
  end
end

if $PROGRAM_NAME == __FILE__
  abort "usage: rc6_report.rb --two-hours|--burst LOG" unless ARGV.length == 2 && %w[--two-hours --burst].include?(ARGV.first)
  result = RC6Report.summarize(File.foreach(ARGV.last).map { |line| JSON.parse(line) }, sustained: ARGV.first == "--two-hours")
  puts JSON.pretty_generate(result)
  exit 1 unless result[:failures].empty?
end
