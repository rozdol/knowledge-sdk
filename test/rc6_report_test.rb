# frozen_string_literal: true

require_relative "test_helper"
require_relative "rc6_report"

# Artificial clocks only for negative tests. Qualification uses complete logs.
class RC6ReportTest < Minitest::Test
  def fixture
    write = { "admission" => 0.1, "prepare" => 0.1, "verify" => 0.1,
      "commit" => 0.1, "validation" => 0.3, "write" => 0.6, "search" => 0.5 }
    rows = (1..7200).map do |seq|
      row = { "seq" => seq, "elapsed" => seq, "rss" => 201, "peak" => 210, "live" => 42,
              "pages" => 5, "search" => 0.7 }
      row.merge!(write).merge!("i" => seq / 30, "at" => 100 + seq) if seq % 30 == 1
      row
    end
    [{ "notes" => 100_000, "immutable" => true, "at" => 100, "peak" => 205 }, *rows,
      { "queries" => rows.length, "duration" => 7200, "writes" => 240, "blocked" => 240, "peak" => 210,
        "timings" => write.transform_values { |v| [v] * 3 } }]
  end

  def test_includes_unpaired_queries_and_refuses_incomplete_evidence
    data = fixture
    assert_equal 0.7, RC6Report.summarize(data, sustained: true)[:search][1]
    [[7, "seq", 3], [3, "elapsed", 15], [-1, "duration", 7199], [-1, "blocked", 239],
     [1, "at", 600], [1, "i", 1], [1, "post_gc_live", 45]].each do |idx, field, value|
      bad = data.dup
      bad[idx] = bad[idx].merge(field => value)
      assert_raises(RuntimeError) { RC6Report.summarize(bad, sustained: true) }
    end
    data[2]["search"] = 2.5
    data[2..-2].each { |r| r["elapsed"] += 1.6 }
    data.last["duration"] += 1.6
    assert_includes RC6Report.summarize(data, sustained: true)[:failures], "search"
  end
end
