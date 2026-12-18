# frozen_string_literal: true

require_relative "test_support"
require_relative "../finance/test_support"
require_relative "../agent_platform/health_fixture"

class HistoryTest < Minitest::Test
  include FinanceTestSupport
  History = StructuredDataset::History
  Migration = KnowledgeSDK::HistoryIndexes

  def test_registration_snapshot_and_keyset_under_concurrent_insert
    with_schema_vault do |root|
      engine = dataset_engine(root)
      table = engine.create("weight").fetch("table")
      engine.insert("weight", { observed_at: "2026-10-25T10:00:00Z", weight_kg: 75 })
      engine.database.with_connection do |db|
        db.execute(<<~SQL)
          WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i+1 FROM n WHERE i < 10000)
          INSERT INTO "#{table}" (row_id,observed_at,weight_kg,created_at,updated_at,source,created_by)
          SELECT printf('id_%06d',i),'2026-10-25T10:00:00Z',73,'a','b','synthetic','test' FROM n
        SQL
      end
      reader = StructuredDataset::Reader.new(vault_root: root, database_path: engine.database.path)
      expected = [0, 10_000].flat_map { |offset| reader.query("weight", order: "row_id:asc", offset: offset, limit: 10_000) }
      snapshots = []
      trace = TracePoint.new(:call) do |e|
        snapshots << e.self if e.defined_class == KnowledgeGraph::Repository && e.method_id == :load_records
      end
      pages = []
      trace.enable do
        reader.with_consistent_read do
          reader.describe("weight")
          reader.each_history_page("weight") do |page|
            pages << page
            next unless pages.size == 1
            engine.database.with_connection do |db|
              db.execute("INSERT INTO \"#{table}\" (row_id,observed_at,weight_kg,created_at,updated_at,source,created_by) " \
                         "VALUES ('zzz','2026-10-25T10:00:00Z',72,'a','b','synthetic','test')")
            end
          end
        end
      end
      assert_equal 1, snapshots.size
      assert_equal [10_000, 1], pages.map(&:size)
      assert expected == pages.flatten
      assert_equal 10_002, reader.stats("weight")["row_count"]
      assert_equal 2, reader.query("weight", order: "row_id:asc", offset: 10_000).length
      assert_raises(StructuredDataset::InvalidQuery) { reader.each_history_page("weight", columns: ["row_id", "x; DROP TABLE x"]) {} }
    end
  end

  def test_indexed_average_retains_v18_scan_order
    with_schema_vault do |root|
      engine = dataset_engine(root)
      definition = { slug: "numbers", name: "Numbers", kind: "numbers", purpose: "Synthetic measurements",
                     sensitivity: "private", columns: [{ name: "amount", type: "REAL", index: true }] }
      table = engine.database.quote_identifier(engine.create("numbers", schema: definition).fetch("table"))
      assert_nil engine.stats("numbers").dig("numeric", "amount", "average")
      [1e16, -1e16, 1.0].each { |value| engine.insert("numbers", { amount: value }) }
      expected = engine.database.with_read_connection do |db|
        db.get_first_row("SELECT MIN(amount) AS minimum, MAX(amount) AS maximum, AVG(amount) AS average FROM #{table}")
      end
      assert_equal expected["average"].round(6), engine.stats("numbers").dig("numeric", "amount", "average")
    end
  end

  def test_finance_indexes_and_legacy_results
    with_finance do |root|
      post_events([event("BUY", date: "2026-01-01", quantity: "1.00000001", price: "123.12345678")])
      post_observations([observation])
      before = History.with_legacy_queries { service.holdings(owner_id: OWNER) }
      migration = Migration.new(database: @datasets.database, key: "a" * 32)
      names = migration.install!
      assert_equal 2, names.size
      assert_equal before, service.holdings(owner_id: OWNER)
      reader = StructuredDataset::Reader.new(vault_root: root, database_path: @datasets.database.path)
      reader.each_history_page("finance_events", owner_id: "#{OWNER}' OR 1=1 --") { |page| assert_empty page }
      assert_raises(StructuredDataset::MigrationError) { migration.install! }
      other = Migration.new(database: @datasets.database, key: "b" * 32)
      assert_raises(StructuredDataset::MigrationError) { other.rollback! }
      assert_equal names, migration.rollback!
      assert_equal before, service.holdings(owner_id: OWNER)
    end
  end

  def test_pending_recovery_and_foreign_index_prevent_ddl
    with_schema_vault do |root|
      writer = HealthReadFixture.build(root)
      db = writer.database
      migration = Migration.new(database: db, key: "t" * 32)
      pending = KnowledgeSDK::StorageGate.marker(Pathname.new(root))
      pending.write("synthetic pending operation")
      assert_raises(KnowledgeSDK::StorageGate::Unavailable) { migration.install! }
      pending.delete
      installed = migration.install!
      pending.write("synthetic pending operation")
      assert_raises(KnowledgeSDK::StorageGate::Unavailable) { migration.rollback! }
      pending.delete
      assert_equal installed, migration.rollback!
      name = db.quote_identifier(installed.fetch(0))
      table = db.quote_identifier(writer.describe("clinical_samples").fetch("table"))
      foreign = "CREATE INDEX #{name} ON #{table} (row_id)"
      db.with_connection { |c| c.execute(foreign) }
      assert_raises(StructuredDataset::MigrationError) { migration.install! }
      db.with_read_connection do |c|
        assert_equal foreign, c.get_first_value("SELECT sql FROM sqlite_master WHERE name=?", installed)
        assert_nil c.get_first_value("SELECT 1 FROM sqlite_master WHERE name='sde_history_indexes_v1'")
        assert_equal 3, c.get_first_value("PRAGMA user_version")
      end
    end
  end

  def test_owner_cursor_has_no_gaps_and_keeps_bound_values
    with_finance do |root|
      post_observations([observation(value: "410.76543219")])
      db = @datasets.database
      table = db.quote_identifier(@datasets.describe("finance_observations").fetch("table"))
      Migration.new(database: db, key: "c" * 32).install!
      db.with_connection do |c|
        fields = c.execute("PRAGMA table_info(#{table})").map { |r| r["name"] }
        expressions = fields.map do |field|
          case field
          when "row_id", "observation_key" then "printf('#{field}_%026d',i)"
          when "owner_id" then "CASE WHEN i % 2=0 THEN owner_id ELSE 'other' END"
          when "intent_id" then "NULL"
          else db.quote_identifier(field)
          end
        end
        c.execute(<<~SQL)
          WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i+1 FROM n WHERE i < 20002)
          INSERT INTO #{table} SELECT #{expressions.join(', ')} FROM n CROSS JOIN (SELECT * FROM #{table} LIMIT 1)
        SQL
      end
      reader = StructuredDataset::Reader.new(vault_root: root, database_path: db.path)
      columns = %w[row_id owner_id value]
      pages = []
      reader.each_history_page("finance_observations", owner_id: OWNER, finance: true, columns: columns) { |page| pages << page }
      assert_equal [10_000, 2], pages.map(&:size)
      legacy = []
      History.with_legacy_queries do
        History.each_page(reader, "finance_observations", columns: columns, finance: true) do |page|
          legacy.concat(page.select { |row| row["owner_id"] == OWNER })
        end
      end
      assert legacy == pages.flatten
      assert_equal 10_002, legacy.map { |r| r["row_id"] }.uniq.size
      assert_equal ["410.76543219"], legacy.map { |r| r["value"] }.uniq
    end
  end

  def test_health_index_is_optional_and_replacement_blocks_rollback
    with_schema_vault do |root|
      writer = HealthReadFixture.build(root)
      migration = Migration.new(database: writer.database, key: "h" * 32)
      expected = HealthReadFixture.logical(root)
      names = migration.install!
      assert_equal 1, names.size
      assert_equal expected, HealthReadFixture.logical(root)
      table = writer.describe("clinical_samples").fetch("table")
      writer.database.with_connection do |db|
        assert_equal 3, db.get_first_value("PRAGMA user_version")
        plan = db.execute("EXPLAIN QUERY PLAN SELECT row_id FROM \"#{table}\" WHERE subject_id=? AND analyte=? ORDER BY test_date,row_id", ["s", "a"])
        assert_includes plan.first["detail"], names.first
        db.execute("DROP INDEX #{names.first}")
        db.execute("CREATE INDEX #{names.first} ON \"#{table}\" (row_id)")
      end
      assert_raises(StructuredDataset::MigrationError) { migration.rollback! }
      writer.database.with_read_connection { |db| assert db.get_first_value("SELECT 1 FROM sqlite_master WHERE name=?", names) }
    end
  end
end
