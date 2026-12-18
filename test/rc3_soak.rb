# frozen_string_literal: true

# Fixed synthetic inputs only. No path for an existing Vault.
require "open3"
require "tmpdir"
require "fiddle"
require_relative "validation_rss"
require_relative "../lib/knowledge_graph"

$stdout.sync = true
def now
  Process.clock_gettime(Process::CLOCK_MONOTONIC)
end

def percentiles(values)
  ordered = values.sort
  { n: ordered.size, p50: ordered[(ordered.size - 1) / 2], p95: ordered[(ordered.size * 0.95).ceil - 1],
    max: ordered.last }
end

def writes
  results = Hash.new { |h, k| h[k] = [] }
  # Reverse which version leads every second block to balance time drift.
  (%w[v18 copy copy v18 copy v18 v18 copy] * 2).each_with_index do |mode, batch|
    sdk = mode == "v18" ? ENV.fetch("KG_BASELINE") : File.expand_path("..", __dir__)
    script = File.join(__dir__, "validation_benchmark.rb")
    out, err, status = Open3.capture3({"GEM_PATH" => nil, "GEM_HOME" => nil, "KG_TIMING_SAMPLES" => "1", "KG_VALIDATION_COPY" => mode},
      ENV.fetch("KG_WRITER_RUBY", RbConfig.ruby), "-I#{sdk}/lib", script, "--worker", mode)
    raise err unless status.success?
    rows = JSON.parse(out)
    raise unless rows.size == 20
    results[mode].concat(rows)
    puts JSON.generate(batch: batch, mode: mode, write_ms: rows.map { |r| r.fetch("write_ms") })
  end
  results.transform_values do |rows|
    %w[write_ms read_ms validator_ms prepare_ms commit_ms].map do |k|
      [k, percentiles(rows.map { |r| r.fetch(k) })]
    end.to_h
  end
end

def check_isolation(root, home, index)
  journal = KnowledgeSDK::FileJournal.new(directory: home, key: "t" * 32)
  base = KnowledgeGraph::ExternalValidator.new(vault_root: root, validator_path: KnowledgeSDK.validator_path(root))
  blocked = false
  validator = lambda do |context|
    blocked = Thread.new do
      begin
        index.retrieve("mountain", mode: :hybrid)
        false
      rescue KnowledgeSDK::StorageGate::Unavailable
        true
      end
    end.value
    raise "gate did not reject overlapping search" unless blocked
    base.call(context)
  end
  engine = KnowledgeGraph::Engine.new(vault_root: root, validator: validator, transaction_factory: journal)
  intent = KnowledgeGraph::CreateCapture.new(kind: "idea", title: "Synthetic", body: "Synthetic content",
    source: "test", captured_at: "2026-08-06T12:00:00Z")
  start = now
  engine.execute(intent)
  elapsed = now - start
  raise unless blocked && engine.execute(intent).replayed
  raise unless index.retrieve("mountain workshop code1", mode: :hybrid)[:hits].first[:id] == "d1"
  puts JSON.generate(same_vault_seconds: elapsed, blocked: blocked, replay: true)
end

Dir.mktmpdir do |home|
  KnowledgeSDK.config_path = File.join(home, "config.yml")
  root = File.join(home, "vault")
  Dir.mkdir(root)
  Dir.mkdir(root + "/Notes")
  allowed = {}
  languages = ["северный сад", "mountain workshop", "παλιό λιμάνι"]
  100_000.times do |i|
    path = "Notes/d#{i}.md"
    line = "#{languages[i % 3]} code#{i}"
    File.write(File.join(root, path), "---\nid: d#{i}\ntype: note\nsensitivity: normal\n---\n#{line}\n")
    allowed[path] = { id: "d#{i}", sensitivity: "normal", lines: [line] }
  end
  index = KnowledgeSDK::SemanticIndex.new(vault_root: root, directory: home, model: "axes-grams-v1",
    context: "rc3", policy: "normal", grants: -> { allowed })
  start = now
  raise unless index.sync[:embedded] == 100_000
  puts JSON.generate(build_seconds: now - start, bytes: Dir.glob(home + "/*.vectors*").sum { |f| File.size(f) })
  start = now
  writer = Thread.new { writes }
  samples = []
  mixed = []
  begin
    while writer.alive? || now - start < 300 || samples.size < 200
      writer.value unless writer.alive?
      i = (12_347 * samples.size + 21) % 100_000
      busy = writer.alive?
      t = now
      result = index.retrieve(allowed.fetch("Notes/d#{i}.md")[:lines].first, mode: :hybrid)
      elapsed = now - t
      raise "ranking discrepancy" unless result[:mode] == :hybrid && result[:hits].first[:id] == "d#{i}"
      samples << elapsed
      mixed << elapsed if busy
      puts JSON.generate(query: samples.size, seconds: elapsed, concurrent: busy, rss: peak_mib)
    end
  ensure
    writer.join
  end
  puts JSON.generate(duration: now - start, search: percentiles(samples), mixed: percentiles(mixed),
    rss: peak_mib, writers: writer.value)
  check_isolation(root, home, index)
end
