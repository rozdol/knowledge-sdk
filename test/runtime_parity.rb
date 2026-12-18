# frozen_string_literal: true

require_relative "../lib/knowledge_graph"
require "open3"
require "tmpdir"

program = DATA.read
baseline = File.realpath(ENV.fetch("KG_BASELINE"))
Dir.mktmpdir do |home|
  KnowledgeSDK.config_path = File.join(home, "config.yml")
  root = File.join(home, "vault")
  Dir.mkdir(root)
  engine = KnowledgeGraph::Engine.new(vault_root: root)
  intent = KnowledgeGraph::CreateCapture.new(kind: "idea", title: "Тест", body: "Synthetic body",
    source: "test", captured_at: "2026-08-06T12:00:00Z")
  engine.execute(intent)
  raise unless engine.execute(intent).replayed
  engine.register(KnowledgeGraph::ArchiveEntity) { raise KnowledgeGraph::InvalidIntent, "fixture" }
  begin
    engine.execute(KnowledgeGraph::ArchiveEntity.new(entity_id: "missing"))
  rescue KnowledgeGraph::InvalidIntent
    raise unless engine.audit_log.events.size == 3
  end
  key = KnowledgeGraph::ReceiptStore.new(vault_root: root).fingerprint(intent)
  hashes = [baseline, File.expand_path("..", __dir__)].zip(%w[v18 comparison]).map do |sdk, mode|
    output, status = Open3.capture2(RbConfig.ruby, "-I#{sdk}/lib", "-rknowledge_graph",
      "-e", program, root, key, mode, KnowledgeSDK.config_path.to_s)
    raise "reader failed" unless status.success?
    output
  end
  raise "v18 mismatch" unless hashes.uniq.size == 1
  puts "v18 matches Runtime audit, replay and Activity"
  migration = KnowledgeSDK::Runtime::Migration.new(vault_root: root)
  migration.activate(writers_stopped: true)
  current = File.expand_path("..", __dir__)
  read_hash = lambda do |sdk, source|
    output, status = Open3.capture2(RbConfig.ruby, "-I#{sdk}/lib", "-rknowledge_graph",
      "-e", program, source, key, "direct", KnowledgeSDK.config_path.to_s)
    raise "reader failed" unless status.success?
    output
  end
  raise "cutover mismatch" unless read_hash.call(current, root) == hashes.first
  # The legacy API must fail if an old process tries to append group A.
  legacy = <<~'CODE'
    root = ARGV.fetch(0)
    intent = KnowledgeGraph::CreateCapture.new(kind: "idea", title: "Blocked", body: "Synthetic body",
      source: "test", captured_at: "2026-08-06T12:00:00Z")
    begin
      KnowledgeGraph::Engine.new(vault_root: root).execute(intent)
    rescue StandardError
      exit 0
    end
    exit 1
  CODE
  before = Dir.glob(File.join(root, "**/*"), File::FNM_DOTMATCH).select { |p| File.file?(p) }
    .map { |p| [p, Digest::SHA256.file(p).hexdigest] }
  raise "v18 writer accepted" unless system(RbConfig.ruby, "-I#{baseline}/lib", "-rknowledge_graph",
    "-e", legacy, root)
  after = Dir.glob(File.join(root, "**/*"), File::FNM_DOTMATCH).select { |p| File.file?(p) }
    .map { |p| [p, Digest::SHA256.file(p).hexdigest] }
  raise "legacy write changed files" unless before == after
  writer = KnowledgeGraph::Engine.new(vault_root: root, transaction_factory:
    KnowledgeSDK::FileJournal.new(directory: home, key: "k" * 32))
  raise unless writer.execute(intent).replayed
  writer.execute(KnowledgeGraph::CreateCapture.new(kind: "idea", title: "New", body: "After cutover",
    source: "test", captured_at: "2026-08-06T12:01:00Z"))
  exported = File.join(home, "export")
  migration.export_v18(exported)
  Dir.children(root).reject { |name| name == ".knowledge" }.each do |name|
    FileUtils.cp_r(File.join(root, name), exported)
  end
  raise "export mismatch" unless read_hash.call(current, root) == read_hash.call(baseline, exported)
  puts "v18 write blocked, SQLite and exported v18 Activity match after new writes"
end

__END__
root, key, mode, KnowledgeSDK.config_path = ARGV
read = lambda do |opts|
  audit = KnowledgeGraph::AuditLog.new(vault_root: root, **opts)
  result = KnowledgeGraph::ReceiptStore.new(vault_root: root, **opts).fetch(key)
  activity = KnowledgeActivity::Timeline.new(vault_root: root, cache: false, **opts).all
  raise if activity.empty? || !result.replayed
  rows = [audit.events, audit.find(audit.events.first.fetch("id")), result.intent_type,
          result.entity_ids, result.changed_paths, result.value, result.replayed, activity.map(&:to_h)]
  puts Digest::SHA256.hexdigest(JSON.generate(rows))
end
if mode != "comparison"
  read.call({})
else
  KnowledgeSDK::Runtime.with_comparison(vault_root: root) { |adapter| read.call(runtime: adapter) }
end
