# frozen_string_literal: true

# Run with a trusted, unpacked 38f3b38 source tree. No Vault path is accepted.
require "fileutils"
require "rbconfig"
require "tmpdir"

current = File.expand_path("..", __dir__)
legacy = File.realpath(ARGV.fetch(0))
abort "expected SDK 18.0.0" unless File.read(File.join(legacy, "VERSION")).strip == "18.0.0"
abort "expected a separate baseline" if legacy == current

Dir.mktmpdir("kg-storage-v18-") do |dir|
  plugin = File.join(current, "plugins/personal-crm")
  system_dir = File.join(dir, "source/_System")
  FileUtils.mkdir_p(File.join(system_dir, "Schema"))
  FileUtils.cp_r(File.join(plugin, "schemas"), File.join(system_dir, "Schema/Entity Types"))
  FileUtils.cp_r(File.join(plugin, "relationship_types"), File.join(system_dir, "Relationship Types"))

  run = lambda do |sdk, script|
    env = { "KG_BASELINE" => legacy, "KG_CONFIG" => File.join(dir, "config.yml"), "KG_DATASET_DB" => nil, "KG_VAULT" => nil }
    setup = <<~'CODE'
      require "knowledge_graph"
      base = Pathname.new(ARGV.fetch(0)).realpath
      source = base.join("source")
      vault = base.join("restored")
      db = base.join("restored.sqlite3")
      input = { observed_at: "2026-10-25T10:00:00Z", weight_kg: 72.0 }
    CODE
    abort "storage rehearsal failed" unless system(env, RbConfig.ruby, "-I#{sdk}/lib", "-e", setup + script, dir)
  end

  run.call(current, <<~'CODE')
    KnowledgeSDK.configuration.save!
    StructuredDataset::Engine.new(vault_root: source)
    pilot = ENV["KG_TEST_PILOT"] == "1"
    raise if pilot && ENV["KG_TEST_GROUP_A"] == "1"
    storage = (pilot ? KnowledgeSDK::Storage::Pilot : KnowledgeSDK::Storage).new(vault_root: source)
    state = base.join("state")
    before = base.join("before")
    if pilot
      plan = storage.preflight.fetch("plan_sha256")
      manifest = storage.snapshot(before, expected: plan, writers_stopped: true).fetch("manifest_sha256")
      raise unless storage.migrate(state, expected: plan, backup: before, manifest: manifest,
                                   writers_stopped: true).fetch("mode") == "ready"
    else
      plan = storage.plan.fetch("plan_sha256")
      manifest = storage.backup(before, expected: plan).fetch("manifest_sha256")
      storage.apply(state, expected: plan, backup: before, manifest: manifest)
    end
    store = KnowledgeOrchestration::EventStore.new(vault_root: source)
    bus = KnowledgeOrchestration::EventBus.new(store: store, vault_root: source)
    bus.subscribe(id: "test") { |event| raise unless event.type == "DatasetChanged" }
    session = storage.session(state, event_bus: bus)
    session.execute(:create, "weight", operation_id: "create")
    if ENV["KG_TEST_GROUP_A"] == "1"
      migration = KnowledgeSDK::Runtime::Migration.new(vault_root: source, batch_size: 1)
      migration.prepare
      migration.activate(writers_stopped: true)
    end
    session.execute(:import_rows, "weight", [input, input.merge(weight_kg: 73)], operation_id: "import")
    row = session.writer.query("weight").find { |r| r["weight_kg"] == 73 }
    session.execute(:update, "weight", row.fetch("row_id"), { weight_kg: 74 }, operation_id: "update")
    raise unless session.outbox.drain.map { |e| e["delivery"]["test"] } == ["delivered"] * 3
    target = base.join("latest")
    if pilot
      result = storage.return_to_legacy(state, latest: target, writers_stopped: true)
      raise unless result.fetch("mode") == "legacy"
      info = { "manifest_sha256" => result.fetch("latest_manifest_sha256") }
      plan = storage.plan
    else
      raise unless storage.rollback(state)["mode"] == "legacy"
      plan = storage.plan
      info = storage.backup(target, expected: plan.fetch("plan_sha256"))
    end
    raise unless storage.verify(target, expected: info["manifest_sha256"])["status"] == "ok"
    FileUtils.cp_r(target.join("vault"), vault, preserve: true)
    FileUtils.cp(target.join("dataset.sqlite3"), db)
    if migration
      digest = JSON.parse(target.join("manifest.json").read).fetch("files")
        .fetch("vault/.knowledge/runtime/runtime.sqlite3").fetch("sha256")
      restored = KnowledgeSDK::Runtime::Migration.new(vault_root: vault)
      previous = JSON.parse(target.join("manifest.json").read).fetch("previous_sha256")
      raise unless restored.bind_restored_copy(expected_sha256: digest, expected_previous_sha256: previous,
        writers_stopped: true) == migration.verify
      legacy_check = <<~'RUBY'
        root = ARGV.first
        store = KnowledgeGraph::ReceiptStore.new(vault_root: root)
        raise unless KnowledgeGraph::AuditLog.new(vault_root: root).events.size == 4
        files = Dir[File.join(root, ".knowledge/runtime/receipts/*.json")]
        raise unless files.size == 4 && files.all? { |f| store.fetch(File.basename(f, ".json")).replayed }
      RUBY
      report = restored.rollback(writers_stopped: true) do |candidate|
        system(RbConfig.ruby, "-I#{ENV.fetch("KG_BASELINE")}/lib", "-rknowledge_graph", "-e", legacy_check, candidate.to_s)
      end
      raise unless report["route"] == "export"
    end
    original = KnowledgeSDK::Runtime.compare(vault_root: source)
    raise unless original.fetch("receipts") == 4 && original == KnowledgeSDK::Runtime.compare(vault_root: vault)
    puts "Runtime reconciled #{original.fetch("attempts")} attempts and 4 receipts on both copies"
    rows = session.writer.query("weight").sort_by { |r| r["row_id"] }
    base.join("rows.json").write(JSON.generate(rows))
    puts "Verified #{plan["files"]} files and 3 deliveries"
  CODE
  run.call(legacy, <<~'CODE')
    reader = StructuredDataset::Reader.new(vault_root: vault, database_path: db)
    raise unless reader.query("weight").sort_by { |r| r["row_id"] } == JSON.parse(base.join("rows.json").read)
    receipts = Dir[vault.join(".knowledge/runtime/receipts/*.json").to_s]
    raise unless receipts.size == 4
    store = KnowledgeGraph::ReceiptStore.new(vault_root: vault)
    receipts.each { |file| raise unless store.fetch(File.basename(file, ".json")).replayed }
    writer = StructuredDataset::Engine.new(vault_root: vault, database_path: db)
    writer.insert("weight", input.merge(weight_kg: 76))
    puts "v18 read 4 receipts and added a row"
  CODE
  run.call(current, <<~'CODE')
    reader = StructuredDataset::Reader.new(vault_root: vault, database_path: db)
    raise unless reader.query("weight").map { |r| r["weight_kg"] }.sort == [72, 74, 76]
    report = KnowledgeSDK::Storage.new(vault_root: vault, database_path: db).status
    raise unless report["issues"].empty?
    puts "PASS 3 rows, 0 issues"
  CODE
end
