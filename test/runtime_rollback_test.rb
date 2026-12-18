# frozen_string_literal: true

require_relative "test_helper"

class RuntimeRollbackTest < Minitest::Test
  Runtime = KnowledgeSDK::Runtime

  def fixture
    prior = KnowledgeSDK.config_path
    Dir.mktmpdir do |home|
      KnowledgeSDK.config_path = File.join(home, "config.yml")
      @root = Pathname.new(home).join("vault")
      @root.mkdir
      @engine = KnowledgeGraph::Engine.new(vault_root: @root,
        transaction_factory: KnowledgeSDK::FileJournal.new(directory: home, key: "k" * 32))
      @intent = KnowledgeGraph::CreateCapture.new(kind: "idea", title: "Тест", body: "Synthetic body",
        source: "test", captured_at: "2026-08-06T12:00:00Z")
      @engine.execute(@intent)
      @migration = Runtime::Migration.new(vault_root: @root)
      @a = Runtime::Authority.new(@root)
      @a.dir.join("receipts/unknown.bin").binwrite("\xff".b)
      @migration.activate(writers_stopped: true)
      yield
    end
  ensure
    KnowledgeSDK.config_path = prior
  end

  def rollback
    @migration.rollback(writers_stopped: true) do |copy|
      KnowledgeGraph::AuditLog.new(vault_root: copy).events == @engine.audit_log.events
    end
  end

  def test_both_routes_and_new_generation
    fixture do
      generation = @a.active
      assert_equal "original", rollback["route"]
      assert_equal "files", rollback["mode"]
      assert_nil @a.active
      @migration.activate(writers_stopped: true)
      refute_equal generation, @a.active
      assert @engine.execute(@intent).replayed
      expected = @engine.audit_log.events
      assert_equal "export", rollback["route"]
      assert_equal expected, @engine.audit_log.events
      assert_equal "\xff".b, @a.dir.join("receipts/unknown.bin").binread
      assert_equal 2, @a.dir.children.count { |p| p.join("runtime.sqlite3").file? }
    end
  end

  def test_conflicts_and_verifier
    fixture do
      assert_raises(Runtime::Error) { @migration.rollback }
      assert_raises(Runtime::Error) { @migration.rollback(writers_stopped: true) }
      assert_raises(Runtime::Conflict) { @migration.rollback(writers_stopped: true) { false } }
      assert_raises(Runtime::Conflict) do
        @migration.rollback(writers_stopped: true) { |copy| copy.join(KnowledgeSDK::RUNTIME_PATH, "audit.jsonl").write(""); true }
      end
      @a.previous.join("receipts/unknown.bin").write("foreign")
      assert_raises(Runtime::Conflict) { rollback }
      assert_equal "foreign", @a.previous.join("receipts/unknown.bin").read
      assert_equal 1, @migration.verify["attempts"]
    end
  end

  def test_scoped_reads
    fixture do
      log = @engine.audit_log
      expired = nil
      Runtime.with_snapshot(vault_root: @root) do |reader|
        expired = reader
        assert_same reader.persistent, Runtime.reader(@root).persistent
        Runtime.with_snapshot(vault_root: @root) { |nested| assert_same reader, nested }
        assert_equal log.events, log.each_event.to_a
        assert_raises(KnowledgeSDK::StorageGate::Unavailable) { rollback }
      end
      assert_raises(Runtime::Error) { expired.each_audit.to_a }
      assert @engine.execute(@intent).replayed
    end
  end
end
