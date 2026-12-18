# frozen_string_literal: true

require_relative "test_support"

class StorageReconciliationTest < Minitest::Test
  def test_plain_vault_stays_empty
    with_vault do |root|
      code, output, error = run_cli(root, "storage", "status")
      assert_equal 0, code, error
      assert_equal "dataset_storage_missing", JSON.parse(output).dig("dataset", "code")
      assert_empty Dir.children(root)
    end
  end

  def test_old_schema_is_not_upgraded
    with_schema_vault do |root|
      db = dataset_engine(root)
      db.create("weight")
      path = db.database.path.to_s
      SQLite3::Database.new(path) { |c| c.execute("PRAGMA user_version=1") }
      before = Digest::SHA256.file(path).hexdigest
      code, output, = run_cli(root, "storage", "status")
      assert_equal 1, code
      assert_equal({ "dataset_upgrade_required" => 1 }, JSON.parse(output)["issues"])
      assert_equal before, Digest::SHA256.file(path).hexdigest
    end
  end

  def test_missing_database_with_live_registration
    with_schema_vault do |root|
      dataset_engine(root).create("weight")
      report = KnowledgeSDK::Storage.new(vault_root: root, database_path: File.join(root, "missing")).status
      assert_equal({ "registration_without_table" => 1 }, report["issues"])
    end
  end

  def test_failure_after_create_commit_keeps_graph_registration
    with_schema_vault do |root|
      db = dataset_engine(root)
      db.stub(:publish_change, ->(*_) { raise "synthetic publish failure" }) do
        assert_raises(RuntimeError) { db.create("weight") }
      end
      refute_empty db.describe("weight").fetch("dataset_id")
      assert_empty KnowledgeSDK::Storage.new(vault_root: root).status["issues"]
    end
  end

  def test_process_death_after_sql_commit
    skip "requires fork" unless Process.respond_to?(:fork)
    exercise_failure(:kill)
  end

  def test_approved_insert_with_decision_survives_kill_after_commit
    skip "requires fork" unless Process.respond_to?(:fork)
    exercise_failure(:kill, signed: true)
  end

  def test_publish_failure_after_sql_commit
    exercise_failure(:publish)
  end

  def test_receipt_failure_after_sql_commit
    exercise_failure(:receipt)
  end

  private

  def exercise_failure(point, signed: false)
    with_schema_vault do |root|
      clock = -> { FIXED_TIME }
      db = dataset_engine(root)
      db.create("weight")
      if signed
        key = "test-only" * 4
        KnowledgeSDK::DatasetInsertLog.new(database: db.database, vault_root: root, key: key).install!
        db = StructuredDataset::Engine.new(vault_root: root, clock: clock, insert_commit_key: key)
      end
      store = KnowledgeExtraction::ProposalStore.new(vault_root: root, clock: clock)
      proposal = StructuredDataset::DatasetProposalBuilder.new(
        vault_root: root, proposal_store: store,
        classifier: KnowledgeGraph::ChatIntentResolver.classifier, clock: clock
      ).create("source_type" => "chat", "content" => "My weight is 82.3 kg",
               "captured_at" => FIXED_TIME.iso8601, "origin_source" => "synthetic")
      id = proposal.fetch("proposal_id")
      items = store.load(id).fetch("planned_intents")
      assert_equal ["InsertWeightMeasurement"], items.map { |i| i.dig("intent", "type") }
      store.approve(proposal_id: id, intent_ids: items.map { |i| i.fetch("planned_intent_id") },
                    actor_id: "synthetic-human")
      paths = -> { Dir[File.join(root, KnowledgeSDK::RUNTIME_PATH, "receipts", "*.json")] }
      before = paths.call
      failure = ->(path, _) { raise "synthetic receipt error" if path.include?("/receipts/") }
      factory = ->(r) { KnowledgeGraph::Transaction.new(vault_root: r, after_apply: failure) }
      submit = lambda do |transaction_factory|
        engine = KnowledgeGraph::Engine.new(vault_root: root, clock: clock, transaction_factory: transaction_factory)
        KnowledgeExtraction::ProposalSubmitter.new(
          engine: engine, store: store, clock: clock, dataset_engine: db
        ).submit(id)
      end

      if point == :kill
        child = fork do
          db.stub(:publish_change, ->(*_) { Process.kill("KILL", Process.pid) }) { submit.call(nil) }
          exit! 1
        end
        assert_equal Signal.list.fetch("KILL"), Process.wait2(child).last.termsig
      elsif point == :publish
        db.stub(:publish_change, ->(*_) { raise "synthetic publish failure" }) do
          assert_equal "failed", submit.call(nil)["status"]
        end
      else
        assert_equal "failed", submit.call(factory)["status"]
      end
      assert_equal before, paths.call
      rows = db.query("weight")
      assert_equal 1, rows.length
      if point == :kill
        expected = { "unmatched_approved_intent" => 1 }
      else
        audit = KnowledgeGraph::AuditLog.new(vault_root: root).events.last
        assert_equal "failure", audit["result"]
        assert_equal false, audit["rollback"]
        expected = { "missing_receipt" => 1, "missing_success_audit" => 1 }
      end
      code, output, = run_cli(root, "storage", "status")
      assert_equal 1, code, output
      assert_equal expected, JSON.parse(output)["issues"]
      refute_includes output, "82.3"
      retry_result = submit.call(nil)
      assert_equal true, retry_result.dig("results", 0, "replayed")
      if signed
        db.database.with_read_connection do |connection|
          marker = connection.get_first_row("SELECT * FROM sde_insert_commits_v1 WHERE operation_id!='format'")
          assert_equal rows.first["row_id"], marker["row_id"]
          assert_equal rows.first["intent_id"], marker["intent_id"]
          assert_equal 1, connection.get_first_value("SELECT count(*) FROM sde_activity WHERE action='insert'")
        end
      end
      assert_equal rows, db.query("weight")
      assert_equal 1, (paths.call - before).size
      assert_empty KnowledgeSDK::Storage.new(vault_root: root).status["issues"]
    end
  end
end
