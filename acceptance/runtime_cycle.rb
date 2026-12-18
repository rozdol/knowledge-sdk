# frozen_string_literal: true

require_relative "../lib/knowledge_graph"
require "open3"
require "tmpdir"

baseline = File.realpath(ENV.fetch("KG_BASELINE"))
abort "expected separate v18" unless File.read(File.join(baseline, "VERSION")).strip == "18.0.0" &&
  baseline != File.expand_path("..", __dir__)
program = DATA.read
Dir.mktmpdir("kg-cycle-") do |home|
  KnowledgeSDK.config_path = File.join(home, "config.yml")
  root = Pathname.new(home).join("vault")
  root.mkdir
  run = lambda do |sdk, mode, vault|
    output, status = Open3.capture2({ "KG_VAULT" => nil, "KG_DATASET_DB" => nil, "KG_CONFIG" => KnowledgeSDK.config_path },
      RbConfig.ruby, "-I#{sdk}/lib", "-rknowledge_graph", "-e", program, mode, vault.to_s)
    raise "unexpected reader failure" unless status.success?
    JSON.parse(output)
  end
  current = File.expand_path("..", __dir__)
  first = run.call(baseline, "seed", root)
  raise unless first.fetch("attempts") == 1
  migration = KnowledgeSDK::Runtime::Migration.new(vault_root: root, batch_size: 1)
  back = lambda do |route|
    expected = run.call(current, "inspect", root)
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    report = migration.rollback(writers_stopped: true) do |candidate|
      run.call(baseline, "candidate", candidate).fetch("history") == expected.fetch("history")
    end
    elapsed = (Process.clock_gettime(Process::CLOCK_MONOTONIC) - started) * 1000
    raise unless report.fetch("route") == route
    raise "legacy parity" unless run.call(baseline, "inspect", root) == expected
    puts "v18 verified #{route}, attempts=#{expected.fetch("attempts")}, rollback_ms=#{elapsed.round(2)}"
  end
  migration.activate(writers_stopped: true)
  raise unless run.call(current, "inspect", root) == first
  back.call("original")
  migration.activate(writers_stopped: true)
  graph = KnowledgeGraph::Engine.new(vault_root: root, transaction_factory:
    KnowledgeSDK::FileJournal.new(directory: home, key: "c" * 32))
  intent = KnowledgeGraph::CreateCapture.new(kind: "idea", title: "SQL", body: "Synthetic body",
    source: "test", captured_at: "2026-08-06T12:01:00Z")
  raise if graph.execute(intent).replayed
  raise unless graph.execute(intent).replayed
  back.call("export")
  last = run.call(baseline, "write", root)
  raise unless first.fetch("others") == last.fetch("others") && last.fetch("attempts") == 5
  migration.prepare
  migration.activate(writers_stopped: true)
  raise "second cutover" unless run.call(current, "inspect", root) == last
  raise unless migration.verify == { "attempts" => 5, "receipts" => 3 }
  puts "PASS 5 attempts, 3 receipts, Activity, approvals, event, job, notification"
end

__END__
mode, root = ARGV
graph = KnowledgeGraph::Engine.new(vault_root: root)
capture = lambda do |title, minute|
  KnowledgeGraph::CreateCapture.new(kind: "idea", title: title, body: "Synthetic body",
    source: "test", captured_at: "2026-08-06T12:0#{minute}:00Z")
end
store = KnowledgeExtraction::ProposalStore.new(vault_root: root) unless mode == "candidate"
if mode == "seed"
  graph.execute(capture.call("v18", 0))
  builder = StructuredDataset::DatasetProposalBuilder.new(vault_root: root, proposal_store: store,
    classifier: KnowledgeGraph::ChatIntentResolver.classifier, clock: -> { Time.utc(2026, 8, 6) })
  proposals = [82, 83].map do |value|
    item = builder.create("source_type" => "chat", "content" => "My weight is #{value}.3 kg",
      "captured_at" => "2026-08-06T12:00:00Z", "origin_source" => "synthetic")
    item.fetch("proposal_id")
  end
  ids = store.load(proposals.first).fetch("planned_intents").map { |i| i.fetch("planned_intent_id") }
  store.approve(proposal_id: proposals.first, intent_ids: ids, actor_id: "synthetic-human")
  bus = KnowledgeOrchestration::EventBus.new(vault_root: root,
    store: KnowledgeOrchestration::EventStore.new(vault_root: root))
  event = bus.publish(type: "ReminderDue", source: "test", payload: {})
  job = KnowledgeOrchestration::DurableJobManager.new(vault_root: root).submit(event: event,
    workflow: Struct.new(:id, :version).new("synthetic", 1)) do
    Struct.new(:id, :output_digest).new("synthetic-result", "a" * 64)
  end
  raise unless job.status == "succeeded"
  KnowledgeOrchestration::NotificationStore.new(vault_root: root).create(kind: "info",
    title: "Synthetic", message: "Local", trace_id: event.trace_id, correlation_id: event.correlation_id, source: "test")
elsif mode == "write"
  raise unless graph.execute(capture.call("SQL", 1)).replayed
  raise if graph.execute(capture.call("After rollback", 2)).replayed
end
events = graph.audit_log.events
receipts = KnowledgeGraph::ReceiptStore.new(vault_root: root)
results = events.map do |event|
  row = receipts.fetch(event.fetch("fingerprint"))
  raise unless row.replayed
  [row.intent_type, row.entity_ids, row.changed_paths, row.value]
end
digest = ->(value) { Digest::SHA256.hexdigest(JSON.generate(value)) }
report = { history: digest.call([events, results]), attempts: events.size }
unless mode == "candidate"
  folder = File.join(root, ".knowledge/runtime")
  files = Dir[File.join(folder, "{extraction,orchestration}/**/*")].sort.select { |p| File.file?(p) }
  proposals = Dir[File.join(folder, "extraction/proposals/proposal_*.json")].sort.map { |p| File.basename(p, ".json") }
  raise unless proposals.size == 2 && proposals.count { |id| store.approval(id) } == 1
  raise unless KnowledgeOrchestration::EventStore.new(vault_root: root).events.map(&:sequence) == [1]
  raise unless KnowledgeOrchestration::DurableJobManager.new(vault_root: root).list.size == 1
  raise unless KnowledgeOrchestration::NotificationStore.new(vault_root: root).list.size == 1
  report[:others] = digest.call(files.map { |p| [p.delete_prefix(folder), Digest::SHA256.file(p).hexdigest] })
  report[:activity] = digest.call(KnowledgeActivity::Timeline.new(vault_root: root, cache: false).all.map(&:to_h))
end
puts JSON.generate(report)
