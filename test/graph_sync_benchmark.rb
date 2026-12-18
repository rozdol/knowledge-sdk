# frozen_string_literal: true

require_relative "graph_index_metrics"

# Counting is separate from timing. Never persist SQL, arguments or filenames.
module SyncProbe
  class << self
    attr_accessor :counts
  end

  def initialize(*args, **kw, &block)
    kw.empty? ? super(*args, &block) : super(*args, **kw, &block)
    counts = SyncProbe.counts
    if counts
      counts[:connections] += 1
      trace { |_statement| counts[:sql] += 1 }
    end
  end

  def close
    SyncProbe.counts[:changes] += total_changes if SyncProbe.counts
    super
  end
end
SQLite3::Database.prepend(SyncProbe)

def operate(mode, index, engine, root, number)
  case mode
  when "inventory"
    KnowledgeSDK::GraphIndex.const_get(:Source).new(root)
  when "sync", "rebuild"
    index.public_send(mode)
  when "off", "after_commit"
    engine.execute(KnowledgeGraph::CreateCapture.new(
      capture_id: "capture_" + (number + 10_000).to_s.rjust(26, "0"), kind: "idea",
      title: "Test", body: "Synthetic body", source: "test", captured_at: "2026-08-06T12:00:00Z"
    ))
  end
end

def bench(mode, home)
  KnowledgeSDK.config_path = File.join(home, "config.yml")
  root = Pathname.new(home).realpath.join("synthetic")
  folder = root.join("Captures")
  folder.mkpath
  # Produce the seed with the real Engine so the complete Vault also
  # passes production validation during the write-latency experiment.
  seed = "capture_" + "0" * 26
  KnowledgeGraph::Engine.new(vault_root: root).execute(KnowledgeGraph::CreateCapture.new(
    capture_id: seed, kind: "idea", title: "Sample 0", body: "A synthetic document with tokens",
    source: "test", captured_at: "2026-08-06T12:00:00Z"
  ))
  text = folder.join("#{seed}.md").read
  1.upto(999) do |i|
    id = "capture_" + i.to_s.rjust(26, "0")
    folder.join("#{id}.md").write(text.gsub(seed, id).sub("Sample 0", "Sample #{i}"))
  end
  config = { "dataset_db" => KnowledgeSDK.dataset_path(root).to_s, "sync" => mode == "after_commit" ? mode : "off" }
  File.write(KnowledgeSDK.config_path, YAML.dump("graph_reads" => { root.to_s => config }))
  index = KnowledgeSDK::GraphIndex.new(vault_root: root)
  index.build
  engine = KnowledgeGraph::Engine.new(vault_root: root)
  first = folder.join("capture_00000000000000000000000000.md")
  template = first.read
  times = []
  counts = Hash.new(0)
  21.times do |n|
    first.write(template.sub("Sample 0", "Updated #{n}")) if %w[sync rebuild].include?(mode)
    if n < 20
      start = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      operate(mode, index, engine, root, n)
      times << 1000 * (Process.clock_gettime(Process::CLOCK_MONOTONIC) - start)
    else
      SyncProbe.counts = counts
      operations = %i[binread read write open lstat stat rename unlink fsync copy_stream]
      counter = TracePoint.new(:c_call) do |e|
        next unless operations.include?(e.method_id)
        receiver = e.self
        next unless receiver == File || receiver == IO || receiver.is_a?(File)
        counts[e.method_id] += 1
      end
      counter.enable { operate(mode, index, engine, root, n) }
      SyncProbe.counts = nil
    end
    raise "missed commit" if mode == "after_commit" && index.status["status"] != "ok"
  end
  raise "unexpected status" unless index.status["status"] == (mode == "off" ? "stale" : "ok")
  puts JSON.generate(mode: mode, n: times.size, p50_ms: times.sort[9].round(2), p95_ms: times.sort[18].round(2),
                     peak_mib: peak_mib, probe: counts)
  STDOUT.flush
end

%w[inventory sync rebuild off after_commit].each do |mode|
  Dir.mktmpdir do |home|
    pid = fork { bench(mode, home); exit! 0 }
    raise "benchmark failed" unless Process.wait2(pid).last.success?
  end
end
