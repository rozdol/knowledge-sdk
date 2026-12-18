# frozen_string_literal: true

require_relative "test_support"

class MixedRecoveryTest < Minitest::Test
  KEY = "synthetic-insert" * 3
  VALUES = { observed_at: "2026-08-02T09:30:00Z", weight_kg: 82.3 }.freeze

  def fixture
    with_schema_vault do |root|
      Dir.mktmpdir do |dir|
        @root = root
        @dir = dir
        db = dataset_engine(root)
        db.create("weight")
        KnowledgeSDK::DatasetInsertLog.new(database: db.database, vault_root: root, key: KEY).install!
        @intent = KnowledgeGraph::InsertWeightMeasurement.new(
          **VALUES, source: "synthetic", observation_id: "obs_test", intent_id: "intent_test"
        )
        open_writer
        yield
      end
    end
  end

  def open_writer
    @writer = StructuredDataset::Engine.new(vault_root: @root, insert_commit_key: KEY)
    @factory = KnowledgeSDK::FileJournal.new(directory: @dir, key: "j" * 32, insert_log: @writer.insert_log)
  end

  def engine(factory = @factory)
    graph = KnowledgeGraph::Engine.new(vault_root: @root, transaction_factory: factory)
    StructuredDataset::IntentHandler.new(
      dataset_engine: @writer, proposal_id: "proposal_test",
      approval: { "approval_id" => "approval_test", "actor_id" => "test" }
    ).attach(graph)
  end

  def successes
    File.readlines(engine.audit_log.path).map { |line| JSON.parse(line) }.select { |e| e.dig("intent", "params", "intent_id") == "intent_test" && e["result"] == "success" }
  end

  def receipt
    store = KnowledgeGraph::ReceiptStore.new(vault_root: @root)
    File.join(@root, KnowledgeSDK::RUNTIME_PATH, "receipts", "#{store.fingerprint(@intent)}.json")
  end

  def crash(point)
    skip "requires fork" unless Process.respond_to?(:fork)
    pid = fork do
      factory = lambda do |root|
        tx = @factory.call(root)
        record = tx.instance_variable_get(:@journal)
        if point == :before_commit
          record.define_singleton_method(:prepare_insert) do |*args|
            super(*args)
            Process.kill("KILL", Process.pid)
          end
        elsif point == :after_audit
          record.define_singleton_method(:clear) { Process.kill("KILL", Process.pid) }
        end
        tx
      end
      if point == :after_commit
        @writer.define_singleton_method(:publish_change) { |*_| Process.kill("KILL", Process.pid) }
      end
      engine(factory).execute(@intent)
      exit! 1
    end
    assert_equal Signal.list.fetch("KILL"), Process.wait2(pid).last.termsig
    refute_empty Dir.children(@dir)
    open_writer
  end

  def test_approved_submission_after_crash_uses_recovered_receipt
    fixture do
      clock = -> { FIXED_TIME }
      store = KnowledgeExtraction::ProposalStore.new(vault_root: @root, clock: clock)
      proposal = StructuredDataset::DatasetProposalBuilder.new(
        vault_root: @root, proposal_store: store,
        classifier: KnowledgeGraph::ChatIntentResolver.classifier, clock: clock
      ).create("source_type" => "chat", "content" => "My weight is 82.3 kg",
               "captured_at" => FIXED_TIME.iso8601, "origin_source" => "synthetic")
      id = proposal.fetch("proposal_id")
      submit = lambda do
        KnowledgeExtraction::ProposalSubmitter.new(
          engine: engine, store: store, clock: clock, dataset_engine: @writer
        ).submit(id)
      end
      assert_equal "blocked", submit.call.dig("results", 0, "status")
      assert_empty @writer.query("weight")
      ids = store.load(id).fetch("planned_intents").map { |i| i.fetch("planned_intent_id") }
      store.approve(proposal_id: id, intent_ids: ids, actor_id: "synthetic-human")
      @writer.stub(:publish_change, ->(*_) { raise "lost response" }) do
        assert_equal "failed", submit.call["status"]
      end
      open_writer
      assert_raises(KnowledgeSDK::StorageGate::Unavailable) do
        KnowledgeExtraction::ProposalSubmitter.new(engine: engine, store: store, clock: clock,
          dataset_engine: @writer).submit(id, dry_run: true)
      end
      assert_raises(KnowledgeSDK::StorageGate::Unavailable) { KnowledgeSDK::Runtime.compare(vault_root: @root) }
      @writer.stub(:insert, ->(*_) { flunk "duplicate submission" }) do
        result = submit.call.fetch("results").first
        assert_equal "executed", result["status"]
        assert result["replayed"]
        assert_equal @writer.query("weight").first["row_id"], result.fetch("row_id")
      end
      assert_empty KnowledgeSDK::Storage.new(vault_root: @root).status["issues"]
    end
  end

  def test_generic_insert_result_is_identical_on_replay
    fixture do
      @intent = KnowledgeGraph::InsertDatasetRow.new(
        dataset: "weight", values: VALUES, source: "synthetic", observation_id: "obs_test", intent_id: "intent_test"
      )
      first = engine.execute(@intent)
      refute first.replayed
      assert_equal first.audit_id, successes.fetch(0)["id"]
      assert_equal 1, successes.size
      assert_equal first.value, engine.execute(@intent).value
      assert_empty Dir.children(@dir)
    end
  end

  def test_death_before_commit_leaves_no_receipt_or_success
    fixture do
      crash(:before_commit)
      assert_raises(KnowledgeSDK::StorageGate::Unavailable) { @writer.query("weight") }
      SQLite3::Database.new(@writer.database.path.to_s) { |c| assert_equal 0, c.get_first_value("SELECT count(*) FROM weight") }
      refute File.exist?(receipt)
      refute engine.execute(@intent).replayed
      assert_equal 1, successes.size
      assert_empty Dir.children(@dir)
    end
  end

  def test_death_after_commit_restores_receipt_and_audit_before_dispatch
    fixture do
      crash(:after_commit)
      refute File.exist?(receipt)
      assert_empty successes
      @writer.stub(:insert, ->(*_) { flunk "second insert" }) do
        result = engine.execute(@intent)
        assert result.replayed
        assert_equal @writer.query("weight").first["row_id"], result.value["row_id"]
      end
      assert_equal [false, true], successes.map { |e| e["replayed"] }
      assert File.exist?(receipt)
      assert_empty Dir.children(@dir)
    end
  end

  def test_death_during_cleanup_does_not_duplicate_audit
    fixture do
      crash(:after_audit)
      original = successes.fetch(0)["id"]
      assert engine.execute(@intent).replayed
      assert_equal [original], successes.reject { |e| e["replayed"] }.map { |e| e["id"] }
      assert_empty Dir.children(@dir)
    end
  end

  def test_orphaned_row_prevents_recovery
    fixture do
      crash(:after_commit)
      SQLite3::Database.new(@writer.database.path.to_s) { |c| c.execute("DELETE FROM sde_insert_commits_v1 WHERE operation_id!='format'") }
      assert_raises(StructuredDataset::ConsistencyError) { engine.execute(@intent) }
      refute File.exist?(receipt)
      refute_empty Dir.children(@dir)
    end
  end

  def test_receipt_conflict_preserves_external_content
    fixture do
      crash(:after_commit)
      File.write(receipt, "external")
      assert_raises(KnowledgeGraph::TransactionError) { engine.execute(@intent) }
      assert_equal "external", File.read(receipt)
      refute_empty Dir.children(@dir)
    end
  end

  def test_database_unavailable_and_file_only_restart_both_retain_journal
    fixture do
      crash(:after_commit)
      plain = KnowledgeSDK::FileJournal.new(directory: @dir, key: "j" * 32)
      assert_raises(KnowledgeGraph::TransactionError) { engine(plain).execute(@intent) }
      db = @writer.database.path
      saved = db.sub_ext(".offline")
      db.rename(saved)
      assert_raises(StructuredDataset::StorageUnavailable) { engine.execute(@intent) }
      refute File.exist?(receipt)
      refute_empty Dir.children(@dir)
      saved.rename(db)
      assert engine.execute(@intent).replayed
    end
  end

  def test_conflicting_audit_id_blocks_cleanup
    fixture do
      crash(:after_audit)
      event = successes.first
      File.open(engine.audit_log.path, "a") { |f| f.puts(JSON.generate(event.merge("result" => "failure"))) }
      assert_raises(KnowledgeGraph::AuditError) { engine.execute(@intent) }
      refute_empty Dir.children(@dir)
      assert_raises(KnowledgeSDK::StorageGate::Unavailable) { @writer.query("weight") }
      SQLite3::Database.new(@writer.database.path.to_s) { |c| assert_equal 1, c.get_first_value("SELECT count(*) FROM weight") }
    end
  end

  def test_extra_staged_files_are_refused_before_sql
    fixture do
      graph = engine
      graph.on(:before_commit) { |context| context.transaction.write("extra.md", "unexpected") }
      assert_raises(KnowledgeGraph::TransactionError) { graph.execute(@intent) }
      refute File.exist?(File.join(@root, "extra.md"))
      assert_empty @writer.query("weight")
      assert_empty Dir.children(@dir)
    end
  end

  def test_file_only_or_mismatched_factory_cannot_run_sql
    fixture do
      old = @factory
      open_writer
      [old, KnowledgeSDK::FileJournal.new(directory: @dir, key: "j" * 32)].each do |factory|
        assert_raises(KnowledgeGraph::TransactionError) { engine(factory).execute(@intent) }
      end
      assert_empty @writer.query("weight")
    end
  end
end
