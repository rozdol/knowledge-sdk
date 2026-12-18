# frozen_string_literal: true

# Run explicitly with KG_BASELINE pointing to a trusted archive of 38f3b38.
require_relative "../finance/test_support"
require_relative "../agent_platform/health_fixture"
require "open3"
require "rbconfig"
require "sqlite3"

class HistoryBenchmark < Minitest::Test
  include FinanceTestSupport
  BASELINE = File.realpath(ENV.fetch("KG_BASELINE"))
  CURRENT = File.expand_path("../..", __dir__)
  PROGRAM = DATA.read
  SIZES = [9999, 10_000, 10_001, 99_999, 100_000, 100_001].freeze

  def measure(sdk, root, mode, size)
    env = { "KG_VAULT" => nil, "KG_DATASET_DB" => nil, "KG_CONFIG" => File.join(root, "unused.yml") }
    out, err, status = Open3.capture3(env, RbConfig.ruby, "-I#{sdk}/lib", "-e", PROGRAM, root, mode, OWNER, size.to_s)
    assert status.success?, err
    result = JSON.parse(out)
    puts JSON.generate(result.merge("version" => sdk == CURRENT ? "p1" : "v18"))
    $stdout.flush
    result.fetch("digest")
  end

  def test_health_boundaries
    with_schema_vault do |root|
      engine = HealthReadFixture.build(root)
      db = engine.database
      table = db.quote_identifier(engine.describe("clinical_samples").fetch("table"))
      migration = KnowledgeSDK::HistoryIndexes.new(database: db, key: "benchmark" * 4)
      previous = 12
      SIZES.each do |size|
        db.with_connection do |connection|
          fields = connection.execute("PRAGMA table_info(#{table})").map { |r| r["name"] }
          values = fields.map { |field| field == "row_id" ? "printf('row_%026d',i)" : db.quote_identifier(field) }
          connection.execute(<<~SQL, [previous + 1, size])
            WITH RECURSIVE n(i) AS (SELECT ? UNION ALL SELECT i+1 FROM n WHERE i < ?)
            INSERT INTO #{table} SELECT #{values.join(', ')} FROM n CROSS JOIN
            (SELECT * FROM #{table} WHERE sensitivity='restricted' LIMIT 1)
          SQL
          assert_equal size - 3, connection.get_first_value("SELECT COUNT(*) FROM #{table}")
        end
        previous = size
        expected = %w[health stats].map { |mode| measure(BASELINE, root, mode, size) }
        migration.install!
        assert_equal expected, %w[health stats].map { |mode| measure(CURRENT, root, mode, size) }
        migration.rollback!
      end
    end
  end

  def test_matrix
    assert_equal "18.0.0", File.read(File.join(BASELINE, "VERSION")).strip
    refute_equal CURRENT, BASELINE
    signatures = [BASELINE, CURRENT].map do |sdk|
      with_schema_vault do |root|
        500.times { |i| File.write(File.join(root, "fixture-#{i}.md"), "Synthetic note #{i}\n") }
        measure(sdk, root, "relationship", 502)
      end
    end
    assert_equal signatures.first, signatures.last
    with_finance do |root|
      post_events([event("BUY", date: "2026-01-01", quantity: "1.00000001", price: "123.12345678")])
      post_observations([observation(value: "410.76543219")])
      table = @datasets.database.quote_identifier(@datasets.describe("finance_observations").fetch("table"))
      migration = KnowledgeSDK::HistoryIndexes.new(database: @datasets.database, key: "benchmark" * 4)
      previous = 1
      SIZES.each do |size|
        # Isolated SQL fixture only. Clone one approved sample, with unique
        # operational keys and a synthetic second owner for 90% of the rows.
        @datasets.database.with_connection do |db|
          fields = db.execute("PRAGMA table_info(#{table})").map { |r| r["name"] }
          values = fields.map do |field|
            case field
            when "row_id", "observation_key" then "printf('#{field}_%026d',i)"
            when "intent_id" then "NULL"
            when "owner_id" then "CASE WHEN i % 10=0 THEN owner_id ELSE 'financialowner_01KYYD4HNT4HEWNH1P3DQKTPPG' END"
            else @datasets.database.quote_identifier(field)
            end
          end
          db.execute(<<~SQL, [previous + 1, size, OWNER])
            WITH RECURSIVE n(i) AS (SELECT ? UNION ALL SELECT i+1 FROM n WHERE i < ?)
            INSERT INTO #{table} SELECT #{values.join(', ')} FROM n CROSS JOIN
            (SELECT * FROM #{table} WHERE owner_id=? ORDER BY row_id LIMIT 1)
          SQL
          assert_equal size, db.get_first_value("SELECT COUNT(*) FROM #{table}")
        end
        previous = size
        modes = %w[selection report]
        expected = modes.map { |mode| measure(BASELINE, root, mode, size) }
        migration.install!
        actual = modes.map { |mode| measure(CURRENT, root, mode, size) }
        assert_equal expected, actual
        migration.rollback!
      end
    end
  end
end

__END__
require "knowledge_graph"
require "sqlite3"
require "fiddle"
require "digest"
root, mode, owner, size = ARGV
now = Time.utc(2026, 10, 21, 12)
ids = %w[person_01K1D9VB96W7CS7F4M7K8Q2Z0A person_01K1D9VB96W7CS7F4M7K8Q2Z0B]
metrics = { "mode" => mode, "size" => size.to_i, "sql" => 0, "reads" => 0, "globs" => 0, "snapshots" => 0 }
if mode == "relationship"
  engine = KnowledgeGraph::Engine.new(vault_root: root, clock: -> { now })
  ids.each_with_index do |id, i|
    engine.execute(KnowledgeGraph::CreateEntity.new(entity_type: "person", attributes: {
      id: id, name: "Synthetic #{i}", tier: "active", sensitivity: "private", data_origin: "public", is_self: i.zero?
    }))
  end
else
  database = StructuredDataset::Database.new(vault_root: root)
  reader = StructuredDataset::Reader.new(vault_root: root, database_path: database.path)
  if %w[health stats].include?(mode)
    gateway = AgentPlatform.build(vault_root: root, environment: "read_only", clock: -> { now })
    agent = AgentPlatform::AgentIdentity.new(id: "lab-reader", permissions: %w[graph:read dataset:read health:read])
    selected = gateway.discover(agent: agent).find { |item| item.fetch("capability_id") == "kg.health.lab_series" }
    arguments = { "subject_id" => "person_00000000000000000000000011", "analyte" => 'Novel assay <img src=x onerror=window.injected=true>' }
    request = gateway.issue_request(invocation_token: selected.fetch("invocation_token"), arguments: arguments)
  else
    service = KnowledgeFinance::Service.new(vault_root: root, dataset_engine: reader, clock: -> { now }, include_restricted: true)
    tables = %w[finance_events finance_observations].map { |slug| database.quote_identifier(reader.describe(slug).fetch("table")) }
    database.with_read_connection do |db|
      sql, binds = if defined?(StructuredDataset::History)
                     ["WHERE owner_id=? AND row_id>? ORDER BY row_id LIMIT ? OFFSET ?", [owner, "row_0", 10_000, 0]]
                   else
                     ["ORDER BY row_id LIMIT ? OFFSET ?", [10_000, 10_000]]
                   end
      metrics["plan"] = tables.flat_map do |table|
        db.execute("EXPLAIN QUERY PLAN SELECT * FROM #{table} #{sql}", binds).map { |r| r["detail"] }
      end
    end
  end
end
SQLite3::Database.prepend(Module.new do
  define_method(:initialize) do |*args, &block|
    super(*args, &block)
    trace { |_query| metrics["sql"] += 1 }
  end
end)
File.singleton_class.prepend(Module.new do
  [:read, :binread].each do |method|
    define_method(method) { |*args| metrics["reads"] += 1; super(*args) }
  end
end)
metrics["opens"] = 0
File.singleton_class.prepend(Module.new do
  define_method(:open) { |*args, &block| metrics["opens"] += 1; super(*args, &block) }
end)
Dir.singleton_class.prepend(Module.new do
  define_method(:glob) { |*args, &block| metrics["globs"] += 1; super(*args, &block) }
end)
KnowledgeGraph::Repository.prepend(Module.new do
  define_method(:load_records) { metrics["snapshots"] += 1; super() }
end)
GC.start
start = Process.clock_gettime(Process::CLOCK_MONOTONIC)
begin
  value = case mode
          when "relationship"
            result = engine.execute(KnowledgeGraph::AddRelationship.new(source: ids.first, predicate: "knows", target: ids.last))
            [result.intent_type, result.changed_paths.size, result.replayed]
          when "health"
            result = gateway.execute(request: request, agent: agent)
            raise result.to_h.inspect unless result.success?
            limited = Array(result.payload["limitations"]).include?("laboratory_source_bound_reached")
            raise result.payload.inspect unless limited == (size.to_i > 100_000)
            raise "missing visible results" unless limited || %w[ok partial].include?(result.payload["status"])
            result.payload
          when "stats"
            reader.stats("clinical_samples")
          when "selection"
            (defined?(StructuredDataset::History) ? service.rows("finance_observations", owner_id: owner) : service.rows("finance_observations")).select { |row| row["owner_id"] == owner }
          when "report"
            service.holdings(owner_id: owner)
          end
rescue KnowledgeFinance::InvalidFinance => error
  raise unless size.to_i >= 100_000 && error.message.include?("100000")
  value = [error.class.name, error.message]
  metrics["refused"] = true
end
metrics["ms"] = ((Process.clock_gettime(Process::CLOCK_MONOTONIC) - start) * 1000).round(2)
raise "incorrect boundary" unless !!metrics["refused"] == (%w[selection report].include?(mode) && size.to_i >= 100_000)
if RUBY_PLATFORM.match?(/darwin|linux/) && Fiddle::SIZEOF_LONG == 8
  # Darwin and Linux LP64 place ru_maxrss after two 16-byte timevals.
  # The timeval bytes can form multibyte characters in a UTF-8 string.
  data = "\0".b * 256
  status = Fiddle::Function.new(Fiddle::Handle::DEFAULT["getrusage"], [Fiddle::TYPE_INT, Fiddle::TYPE_VOIDP], Fiddle::TYPE_INT).call(0, data)
  metrics["peak_mib"] = (data.byteslice(32, 8).unpack1("l!") / (RUBY_PLATFORM.include?("darwin") ? 1048576.0 : 1024.0)).round(2) if status.zero?
end
metrics["digest"] = Digest::SHA256.hexdigest(JSON.generate(value))
puts JSON.generate(metrics)
