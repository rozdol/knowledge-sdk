# frozen_string_literal: true

require_relative "test_helper"

class PilotTest < Minitest::Test
  def setup
    @dir = Dir.mktmpdir
    @old = KnowledgeSDK.config_path
    KnowledgeSDK.config_path = File.join(@dir, "config.yml")
    @root = File.join(@dir, "synthetic")
    Dir.mkdir(@root)
    @db = File.join(@dir, "external.sqlite3")
    StructuredDataset::Engine.new(vault_root: @root, database_path: @db)
    @pilot = KnowledgeSDK::Storage::Pilot.new(vault_root: @root, database_path: @db)
    @state = File.join(@dir, "state")
    @backup = File.join(@dir, "before")
    @plan = @pilot.preflight.fetch("plan_sha256")
  end

  def teardown
    KnowledgeSDK.config_path = @old
    FileUtils.remove_entry_secure(@dir)
  end

  def snapshot
    @pilot.snapshot(@backup, expected: @plan, writers_stopped: true).fetch("manifest_sha256")
  end

  def test_preflight_rejects_missing_success_receipt
    engine = KnowledgeGraph::Engine.new(vault_root: @root)
    engine.execute(KnowledgeGraph::CreateCapture.new(kind: "idea", title: "Test", body: "Synthetic body",
      source: "test", captured_at: "2026-08-06T12:00:00Z"))
    @pilot.preflight
    key = engine.audit_log.events.last.fetch("fingerprint")
    File.unlink(File.join(@root, KnowledgeSDK::Runtime::Files.receipt_path(key)))
    assert_raises(KnowledgeSDK::Runtime::Error) { @pilot.preflight }
  end

  def test_postflight_rejects_ddl_drift
    hash = snapshot
    @pilot.migrate(@state, expected: @plan, backup: @backup, manifest: hash, writers_stopped: true)
    SQLite3::Database.open(@db) { |db| db.execute("CREATE VIEW drift AS SELECT 1") }
    assert_raises(KnowledgeSDK::Error) { @pilot.postflight(@state, backup: @backup, manifest: hash) }
  end

  def test_cycle
    hash = snapshot
    args = { backup: @backup, manifest: hash, expected: @plan, writers_stopped: true }
    assert_equal "ready", @pilot.migrate(@state, **args)["mode"]
    assert_raises(KnowledgeSDK::Error) { @pilot.preflight }
    assert_raises(KnowledgeSDK::Error) { @pilot.postflight(@state, backup: @backup, manifest: "x") }
    latest = File.join(@dir, "latest")
    result = @pilot.return_to_legacy(@state, latest: latest, writers_stopped: true)
    assert_equal "legacy", result["mode"]
    assert_equal result.fetch("latest_manifest_sha256"), JSON.parse(File.read(File.join(@state, "state.json"))).fetch("latest_manifest_sha256")
    assert_equal "ok", @pilot.verify(latest, expected: result["latest_manifest_sha256"])["status"]
    assert_raises(KnowledgeSDK::Error) { @pilot.session(@state) }
  end

  def test_reject_drift_and_tampering
    assert_raises(KnowledgeSDK::Error) { @pilot.snapshot(@backup, expected: @plan, writers_stopped: false) }
    hash = snapshot
    File.write(File.join(@root, "changed.md"), "changed")
    assert_raises(KnowledgeSDK::Error) do
      @pilot.migrate(@state, expected: @plan, backup: @backup, manifest: hash, writers_stopped: true)
    end
    refute File.exist?(@state)
    File.open(File.join(@backup, "dataset.sqlite3"), "ab") { |f| f.write("x") }
    assert_raises(KnowledgeSDK::Error) { @pilot.verify(@backup, expected: hash) }
  end

  def test_drift_between_backup_and_rollback
    @pilot.migrate(@state, expected: @plan, backup: @backup, manifest: snapshot, writers_stopped: true)
    previous = @pilot.plan.fetch("plan_sha256")
    File.write(File.join(@root, "new.md"), "new data")
    assert_raises(KnowledgeSDK::Error) { @pilot.rollback(@state, expected: previous) }
    assert @pilot.session(@state)
    assert_equal "new data", File.read(File.join(@root, "new.md"))
  end
end
