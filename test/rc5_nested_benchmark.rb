# frozen_string_literal: true

require "tmpdir"
require_relative "../lib/knowledge_graph"

# Independent nested profile. Does not extend the semantic search allowlist.
Dir.mktmpdir("kg-rc5-nested") do |home|
  KnowledgeSDK.config_path = File.join(home, "config.yml")
  root = File.join(home, "vault")
  100.times do |branch|
    leaf = File.join(root, "Notes", "group#{branch / 10}", "leaf#{branch}")
    FileUtils.mkdir_p(leaf)
    1000.times { |id| File.write(File.join(leaf, "#{id}.md"), "Synthetic #{id}") }
  end
  journal = KnowledgeSDK::FileJournal.new(directory: home, key: "t" * 32)
  engine = KnowledgeGraph::Engine.new(vault_root: root, transaction_factory: journal)
  writes = 20.times.map do |i|
    intent = KnowledgeGraph::CreateCapture.new(capture_id: "capture_" + i.to_s.rjust(26, "0"),
      kind: "idea", title: "Nested #{i}", body: "Synthetic body #{i}", source: "test",
      captured_at: "2026-08-06T12:00:00Z")
    start = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    raise if engine.execute(intent).replayed
    Process.clock_gettime(Process::CLOCK_MONOTONIC) - start
  end
  raise unless KnowledgeCapture::Store.new(vault_root: root).all.size == writes.size
  raise unless Dir.glob("Notes/**/*.md", base: root).size == 100_000
  puts JSON.generate(notes: 100_000, writes: writes, p95: writes.sort.fetch(18))
end
