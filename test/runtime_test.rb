# frozen_string_literal: true

require_relative "test_helper"

class RuntimeTest < Minitest::Test
  Runtime = KnowledgeSDK::Runtime
  def test_concurrent_projections_and_fail_closed
    fixture do |root|
      before = tree
      expected = @engine.audit_log.events
      results = Array.new(4) do
        Thread.new do
          Runtime.with_comparison(vault_root: root) do |reader|
            sql = reader.instance_variable_get(:@sql)
            audit = KnowledgeGraph::AuditLog.new(vault_root: root, runtime: sql)
            store = KnowledgeGraph::ReceiptStore.new(vault_root: root, runtime: sql)
            [audit.events, store.fetch(@key).replayed, sql.receipt(@key)]
          end
        end
      end
      results.each { |job| assert_equal [expected, true, File.binread(@receipt)], job.value }
      SQLite3::Database.stub(:new, ->(*) { raise SQLite3::Exception, "private" }) do
        error = assert_raises(Runtime::Error) { Runtime.compare(vault_root: root) }
        refute_includes error.message, "private"
      end
      assert_equal before, tree
      assert_raises(Runtime::Error) do
        Runtime.with_comparison(vault_root: root) do |reader|
          time = File.mtime(@receipt)
          File.binwrite(@receipt, File.binread(@receipt).sub("Synthetic", "Alternate"))
          File.utime(time, time, @receipt)
          reader.receipt(@key)
        end
      end
    end
  end


  def fixture
    with_vault do |root|
      @root = root
      @engine = KnowledgeGraph::Engine.new(vault_root: root)
      @intent = KnowledgeGraph::CreateCapture.new(kind: "idea", title: "Тест", body: "Synthetic body",
        source: "test", captured_at: "2026-08-06T12:00:00Z")
      @engine.execute(@intent)
      assert @engine.execute(@intent).replayed
      @key = KnowledgeGraph::ReceiptStore.new(vault_root: root).fingerprint(@intent)
      @receipt = File.join(root, Runtime::Files.receipt_path(@key))
      @audit = @engine.audit_log.path
      yield root
    end
  end

  def tree
    Dir.glob(File.join(@root, "**/*"), File::FNM_DOTMATCH).sort.map do |path|
      [path, File.file?(path) && [File.mtime(path), Digest::SHA256.file(path).hexdigest]]
    end
  end

  def test_attempts_receipt_activity_and_no_dispatch
    fixture do |root|
      @engine.register(KnowledgeGraph::ArchiveEntity) { raise KnowledgeGraph::InvalidIntent, "fixture" }
      assert_raises(KnowledgeGraph::InvalidIntent) { @engine.execute(KnowledgeGraph::ArchiveEntity.new(entity_id: "missing")) }
      expected = @engine.audit_log.events
      assert_equal %w[success success failure], expected.map { |e| e["result"] }
      # Keep unknown fields, human formatting and original line endings.
      @audit.binwrite(@audit.binread.gsub("\n", "\r\n"))
      File.binwrite(@receipt, "  " + File.binread(@receipt))
      activity = KnowledgeActivity::Timeline.new(vault_root: root, cache: false).all.map(&:to_h)
      refute_empty activity
      before = tree
      report = Runtime.compare(vault_root: root)
      assert_equal({ "status" => "ok", "attempts" => 3, "receipts" => 1 }, report)
      Runtime.with_comparison(vault_root: root) do |reader|
        audit = KnowledgeGraph::AuditLog.new(vault_root: root, runtime: reader)
        assert_raises(Runtime::Error) { audit.append_once(expected.first) }
        assert_equal @audit, audit.path
        assert_equal expected, audit.events
        assert_equal expected.first, audit.find(expected.first.fetch("id"))
        assert_equal @audit.binread, reader.each_audit.to_a.join
        receipts = KnowledgeGraph::ReceiptStore.new(vault_root: root, runtime: reader)
        assert_nil receipts.fetch("f" * 64)
        bytes = nil
        result = receipts.fetch(@key) { |raw| bytes = raw }
        assert result.replayed
        assert_raises(Runtime::Error) { receipts.stage(nil, @key, @intent, result) }
        assert_equal File.binread(@receipt), bytes
        actual = KnowledgeActivity::Timeline.new(vault_root: root, runtime: reader).all
        assert_equal activity, actual.map(&:to_h)
        assert_raises(Runtime::Error) { Runtime.reader(File.dirname(root), reader) }
      end
      assert_equal before, tree
    end
  end

  def test_empty_missing_pending_and_malformed
    with_vault do |root|
      assert_equal 0, Runtime.compare(vault_root: root)["attempts"]
      assert_empty Dir.children(root)
    end
    fixture do |root|
      marker = KnowledgeSDK::StorageGate.marker(Pathname.new(root))
      marker.write("pending")
      assert_raises(KnowledgeSDK::StorageGate::Unavailable) { Runtime.compare(vault_root: root) }
      marker.delete
      raw = File.binread(@receipt)
      File.binwrite(@receipt, raw.sub(@key, "d" * 64))
      assert_raises(Runtime::Error) { Runtime.compare(vault_root: root) }
      File.binwrite(@receipt, raw)
      File.open(@audit, "a") { |f| f.write('{"secret":"not-public"') }
      error = assert_raises(Runtime::Error) { Runtime.compare(vault_root: root) }
      refute_includes error.message, "not-public"
    end
  end

  def test_changed_files_and_query_only
    fixture do |root|
      assert_raises(Runtime::Error) do
        Runtime.with_comparison(vault_root: root) do |reader|
          db = reader.instance_variable_get(:@sql).instance_variable_get(:@db)
          assert_equal 1, db.get_first_value("PRAGMA query_only")
          assert_raises(SQLite3::Exception) { db.execute("DELETE FROM receipts") }
          File.open(@audit, "a") { |f| f.write(@audit.readlines.first) }
        end
      end
      assert_raises(Runtime::Error) do
        Runtime.with_comparison(vault_root: root) do |reader|
          File.delete(@receipt)
          reader.receipt(@key)
        end
      end
    end
  end

  def test_legacy_proposal_paths_and_activity_budget
    fixture do |root|
      files = Runtime.reader(root)
      assert_equal [1, @audit.size], files.activity_usage
      id = "proposal_" + "0" * 26
      store = KnowledgeExtraction::ProposalStore.new(vault_root: root)
      path = store.path_for(id)
      path.dirname.mkpath
      path.write(JSON.generate("proposal_id" => id))
      reader = KnowledgeExtraction::ProposalReader.new(vault_root: root, runtime: files)
      assert_equal store.load(id), reader.load(id)
      assert_nil reader.approval(id)
      assert_equal [2, @audit.size + path.size], files.activity_usage
      assert_raises(KnowledgeExtraction::PlanningFailure) { reader.load("../other") }
      path.delete
      File.symlink(@audit, path)
      assert_raises(Runtime::Error) { reader.load(id) }
    end
  end
end
