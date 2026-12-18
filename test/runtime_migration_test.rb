# frozen_string_literal: true

require_relative "test_helper"

class RuntimeMigrationTest < Minitest::Test
  Runtime = KnowledgeSDK::Runtime

  def fixture
    prior = KnowledgeSDK.config_path
    Dir.mktmpdir do |home|
      KnowledgeSDK.config_path = File.join(home, "config.yml")
      @root = Pathname.new(home).join("vault")
      @root.mkdir
      @journal = KnowledgeSDK::FileJournal.new(directory: home, key: "k" * 32)
      @engine = KnowledgeGraph::Engine.new(vault_root: @root, transaction_factory: @journal)
      @intent = capture(1)
      @engine.execute(@intent)
      @migration = Runtime::Migration.new(vault_root: @root, batch_size: 1)
      @authority = Runtime::Authority.new(@root)
      yield
    end
  ensure
    KnowledgeSDK.config_path = prior
  end

  def capture(n)
    KnowledgeGraph::CreateCapture.new(kind: "idea", title: "Тест #{n}", body: "Synthetic body",
      source: "test", captured_at: "2026-08-06T12:00:00Z")
  end

  def activate
    @migration.activate(writers_stopped: true)
  end

  def test_mismatch_and_unknown_status_rejected
    fixture do
      path = Runtime::Files.new(vault_root: @root).audit_path
      audit = JSON.parse(path.binread)
      [{"intent_type" => "Other"}, {"result" => "unknown"}].each do |change|
        path.binwrite(JSON.generate(audit.merge(change)) + "\n")
        assert_raises(Runtime::Error) { @migration.prepare }
      end
    end
  end

  def test_failure_does_not_authorize_receipt
    fixture do
      path = Runtime::Files.new(vault_root: @root).audit_path
      raw = path.binread
      failure = JSON.parse(raw).merge("result" => "failure", "id" => "failed-attempt")
      path.binwrite(JSON.generate(failure) + "\n")
      assert_raises(Runtime::Error) { @migration.prepare }
      path.binwrite(JSON.generate(failure).b + "\n".b + raw.b)
      activate
      assert_equal 2, @migration.verify["attempts"]
    end
  end

  def test_fence_and_fresh_reads
    fixture do
      original = @engine.audit_log.events
      ids = KnowledgeActivity::Timeline.new(vault_root: @root, cache: false).all.map(&:id)
      @migration.prepare
      assert_equal 2, @migration.prepare["reused_batches"]
      assert_raises(Runtime::Error) { @migration.activate }
      @engine.execute(@intent)
      assert_equal [2, 1], activate.values_at("attempts", "receipts")
      assert_equal original.first, @engine.audit_log.find(original.first["id"])
      assert_equal ids, KnowledgeActivity::Timeline.new(vault_root: @root, cache: false).all.map(&:id)
      assert_raises(SystemCallError) { File.open(@engine.audit_log.path, "a") {} }
      assert_raises(KnowledgeGraph::TransactionError) { KnowledgeGraph::Engine.new(vault_root: @root).execute(capture(2)) }
      assert @engine.execute(@intent).replayed
      refute @engine.execute(capture(2)).replayed
      assert_equal [4, 2], @migration.verify.values_at("attempts", "receipts")
      assert_equal 2, @authority.previous.join("audit.jsonl").readlines.size
      readers = Array.new(4) do
        Thread.new do
          Runtime.with_snapshot(vault_root: @root) do |reader|
            KnowledgeGraph::AuditLog.new(vault_root: @root, runtime: reader).events
          end
        end
      end
      readers.each { |job| assert_equal @engine.audit_log.events, job.value }
      dest = @root.dirname.join("export")
      assert_equal @migration.verify, @migration.export_v18(dest)
      assert_equal @engine.audit_log.events, KnowledgeGraph::AuditLog.new(vault_root: dest).events
      assert_raises(Runtime::Error) { @migration.export_v18(dest) }
      @authority.db.rename(@authority.dir.join("offline"))
      assert_raises(Runtime::Error) { @engine.audit_log.events }
      assert_raises(Runtime::Error) { @engine.execute(@intent) }
      refute @authority.db.exist?
    end
  end

  def test_changed_history_collision_and_pending
    fixture do
      @migration.prepare
      log = @engine.audit_log.path
      marker = KnowledgeSDK::StorageGate.marker(@root)
      marker.write("pending")
      assert_raises(KnowledgeSDK::StorageGate::Unavailable) { activate }
      marker.delete
      raw = log.binread
      log.binwrite(raw + raw)
      assert_raises(Runtime::Error) { activate }
      log.binwrite(raw.gsub("\n","\r\n"))
      path = @authority.dir.join("receipts").children.first
      bytes = " ".b + path.binread
      path.binwrite(bytes)
      path.dirname.join("unknown.txt").write("keep")
      activate
      assert_equal "keep", @authority.previous.join("receipts/unknown.txt").read
      assert_equal bytes, Runtime.reader(@root).receipt(path.basename(".json").to_s)
      assert_equal raw.gsub("\n","\r\n"), Runtime.reader(@root).each_audit.to_a.join
      @authority.pointer.delete
      assert_raises(Runtime::Error) { @engine.audit_log.events }
    end
  end

  def test_corruption_and_deleted_pair
    fixture do
      @migration.prepare
      @engine.audit_log.path.binwrite("")
      path = @authority.dir.join("receipts").children.first
      assert_raises(Runtime::Error) { activate }
      path.delete
      assert_equal [0, 0], activate.values_at("attempts", "receipts")
      @authority.db.binwrite("invalid")
      assert_raises(Runtime::Error) { @migration.verify }
      assert_raises(Runtime::Error) { @engine.audit_log.events }
    end
  end
end
