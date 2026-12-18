# frozen_string_literal: true

require_relative "test_support"

class DatasetInsertLogTest < Minitest::Test
  KEY = "synthetic-private-test-key-123456".freeze
  VALUES = { observed_at: "2026-10-25T12:00:00Z", weight_kg: 71.5 }.freeze
  AUDIT = { intent_id: "intent_one", approval_id: "approval_one", proposal_id: "proposal_one" }.freeze
  Error = StructuredDataset::ConsistencyError

  def fixture
    with_schema_vault do |root|
      @root = root
      @legacy = dataset_engine(root)
      @legacy.create("weight")
      @db = @legacy.database
      @log = KnowledgeSDK::DatasetInsertLog.new(database: @db, vault_root: root, key: KEY)
      yield
    end
  end

  def writer(key = KEY)
    StructuredDataset::Engine.new(vault_root: @root, actor_id: "synthetic", insert_commit_key: key)
  end

  def counts
    @db.with_read_connection do |c|
      ["weight", "sde_activity WHERE action='insert'", "sde_insert_commits_v1 WHERE operation_id!='format'"].map do |table|
        c.get_first_value("SELECT count(*) FROM #{table}")
      end
    end
  end

  def test_explicit_install_and_legacy_interoperability
    fixture do
      assert_raises(Error) { writer }
      assert @log.install!
      assert_raises(Error) { @log.install! }
      assert_raises(Error) { writer("z" * 32) }
      writer.insert("weight", VALUES)
      @legacy.insert("weight", VALUES.merge(weight_kg: 75.0))
      reader = StructuredDataset::Reader.new(vault_root: @root, database_path: @db.path)
      assert_equal "ready", reader.availability["status"]
      assert_equal 2, reader.query("weight").size
      assert_equal [2, 2, 1], counts
      @db.with_read_connection { |c| assert_equal 3, c.get_first_value("PRAGMA user_version") }
    end
  end

  def test_name_collision_is_preserved
    fixture do
      @db.with_connection { |c| c.execute("CREATE TABLE SDE_INSERT_COMMITS_V1 (custom TEXT)") }
      assert_raises(Error) { @log.install! }
      @db.with_read_connection { |c| assert_equal "custom", c.get_first_row("PRAGMA table_info(sde_insert_commits_v1)")["name"] }
    end
  end

  def test_signed_replay_checks_request_approval_and_result
    fixture do
      @log.install!
      first = writer.insert("weight", VALUES, AUDIT)
      retry_row = writer.insert("weight", VALUES, AUDIT)
      assert retry_row["replayed"]
      assert_equal first["row_id"], retry_row["row_id"]
      assert_equal first["dataset_activity_id"], retry_row["dataset_activity_id"]
      assert_raises(Error) { writer.insert("weight", VALUES.merge(weight_kg: 73), AUDIT) }
      assert_raises(Error) { writer.insert("weight", VALUES, AUDIT.merge(approval_id: "changed")) }
      @db.with_connection { |c| c.execute("UPDATE weight SET weight_kg=72") }
      assert_raises(Error) { writer.insert("weight", VALUES, AUDIT) }
      assert_equal [1, 1, 1], counts
    end
  end

  def test_invalid_log_rolls_back_row_and_activity
    fixture do
      @log.install!
      engine = writer
      @db.with_connection { |c| c.execute("UPDATE sde_insert_commits_v1 SET signature='corrupt'") }
      assert_raises(Error) { engine.insert("weight", VALUES, AUDIT) }
      assert_equal [0, 0, 0], counts
    end
  end

  def test_wrong_version_fails_without_migration
    fixture do
      @log.install!
      @db.with_connection { |c| c.execute("PRAGMA user_version=2") }
      assert_raises(Error) { writer }
      @db.with_read_connection { |c| assert_equal 2, c.get_first_value("PRAGMA user_version") }
    end
  end

  def test_crash_with_marker_written_before_commit_rolls_back_everything
    skip "requires fork" unless Process.respond_to?(:fork)
    fixture do
      @log.install!
      pid = fork do
        engine = writer
        engine.database.define_singleton_method(:transaction) do |c, decision: nil, &block|
          super(c, decision: decision) do
            block.call
            exit! 2 unless c.get_first_value("SELECT count(*) FROM sde_insert_commits_v1") == 2
            Process.kill("KILL", Process.pid)
          end
        end
        engine.insert("weight", VALUES, AUDIT)
        exit! 1
      end
      assert_equal Signal.list.fetch("KILL"), Process.wait2(pid).last.termsig
      assert_equal [0, 0, 0], counts
      refute writer.insert("weight", VALUES, AUDIT)["replayed"]
      assert_equal [1, 1, 1], counts
    end
  end

  def test_missing_decision_does_not_authorize_replay
    fixture do
      @log.install!
      writer.insert("weight", VALUES, AUDIT)
      @db.with_connection { |c| c.execute("DELETE FROM sde_insert_commits_v1 WHERE operation_id!='format'") }
      assert_raises(Error) { writer.insert("weight", VALUES, AUDIT) }
      assert_equal [1, 1, 0], counts
    end
  end

  def test_uncertain_commit_without_decision_never_returns_success
    fixture do
      @log.install!
      engine = writer
      simulate_lost_acknowledgement(engine, "ROLLBACK")
      assert_raises(IOError) { engine.insert("weight", VALUES, AUDIT) }
      assert_equal [0, 0, 0], counts
    end
  end

  def test_tampered_activity_blocks_replay
    fixture do
      @log.install!
      writer.insert("weight", VALUES, AUDIT)
      @db.with_connection { |c| c.execute("UPDATE sde_activity SET actor_id='changed' WHERE action='insert'") }
      assert_raises(Error) { writer.insert("weight", VALUES, AUDIT) }
      assert_equal [1, 1, 1], counts
    end
  end

  def test_commit_acknowledgement_lost_after_durable_insert
    fixture do
      @log.install!
      engine = writer
      simulate_lost_acknowledgement(engine, "COMMIT")
      result = engine.insert("weight", VALUES, AUDIT)
      assert_equal false, result["replayed"]
      assert_equal result["row_id"], writer.insert("weight", VALUES, AUDIT)["row_id"]
      assert_equal [1, 1, 1], counts
    end
  end

  private

  def simulate_lost_acknowledgement(engine, outcome)
    database = engine.database
    database.define_singleton_method(:with_connection) do |&block|
      super() do |c|
        c.define_singleton_method(:execute) do |sql, *args, &callback|
          result = super(sql == "COMMIT" ? outcome : sql, *args, &callback)
          raise IOError, "lost acknowledgement" if sql == "COMMIT"
          result
        end
        block.call(c)
      end
    end
  end
end
