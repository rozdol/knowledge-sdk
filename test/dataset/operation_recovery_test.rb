# frozen_string_literal: true

require_relative "test_support"
require_relative "../agent_platform/test_support"
require_relative "../finance/test_support"

class OperationRecoveryTest < Minitest::Test
  include FinanceTestSupport
  KEY = "synthetic-operations-key" * 2
  ROW = { observed_at: "2026-10-25T10:00:00Z", weight_kg: 75.0 }.freeze
  Blocked = KnowledgeSDK::StorageGate::Unavailable

  def fixture(finance: false)
    public_send(finance ? :with_finance : :with_schema_vault) do |root|
      Dir.mktmpdir do |dir|
        @root, @dir = root, dir
        db = dataset_engine(root).database
        log = KnowledgeSDK::DatasetInsertLog.new(database: db, vault_root: root, key: KEY)
        log.install!
        KnowledgeSDK::DatasetOperations.new(log).install!
        restart
        yield
      end
    end
  end

  def restart
    @writer = StructuredDataset::Engine.new(vault_root: @root, insert_commit_key: KEY)
    @store = KnowledgeOrchestration::EventStore.new(vault_root: @root)
    @bus = KnowledgeOrchestration::EventBus.new(store: @store, vault_root: @root)
    @queue = KnowledgeSDK::DatasetOutbox.new(vault_root: @root, directory: @dir, key: "q" * 32, event_bus: @bus)
    @session = KnowledgeSDK::DatasetSession.new(vault_root: @root, writer: @writer, directory: @dir,
                                                key: "j" * 32, outbox: @queue)
  end

  def execute(action, *args, **options)
    @session.execute(action, "weight", *args, operation_id: "test-#{action}", **options)
  end

  def crash(target, method, after: true, occurrence: 1, &operation)
    skip "requires fork" unless Process.respond_to?(:fork)
    pid = fork do
      target.prepend(Module.new do
        define_method(method) do |*args, **opts, &block|
          occurrence -= 1
          if after || occurrence != 0
            value = opts.empty? ? super(*args, &block) : super(*args, **opts, &block)
          end
          Process.kill("KILL", Process.pid) if occurrence.zero?
          value
        end
      end)
      operation.call
      exit! 1
    end
    assert_equal Signal.list.fetch("KILL"), Process.wait2(pid).last.termsig
    restart
  end

  def test_registration_boundaries_before_and_after_each_publication
    journal = KnowledgeSDK::FileJournal::Record
    points = [[journal, :publish, 1], [journal, :mark_pending, 1], [journal, :prepare_operation, 1],
              [KnowledgeGraph::Transaction, :atomic_write, 1], [KnowledgeGraph::Transaction, :atomic_write, 2],
              [KnowledgeGraph::Transaction, :atomic_write, 3], [KnowledgeGraph::AuditLog, :append_once, 1],
              [KnowledgeGraph::AuditLog, :append_once, 2], [KnowledgeSDK::DatasetOutbox, :enqueue, 1],
              [journal, :clear, 1]]
    points.product([false, true]).each do |(target, method, occurrence), after|
      fixture do
        crash(target, method, after: after, occurrence: occurrence) { execute(:create) }
        @session.recover!
        @session.recover!
        committed = target != journal || method == :clear
        assert_equal committed, !@writer.list.empty?, [method, occurrence, after].inspect
        assert_equal committed, !!execute(:create).replayed
        assert_equal 1, @writer.list.size
        assert_equal 2, Dir.glob(File.join(@root, ".knowledge/runtime/receipts/*.json")).size
        successes = @session.graph.audit_log.events.select { |e| e["result"] == "success" && !e["replayed"] }
        assert_equal 2, successes.size
        2.times { @queue.drain }
        assert_equal ["create"], @store.events.map { |e| e.payload["action"] }
      end
    end
  end

  def test_unrelated_import_cannot_mask_missing_insert
    fixture do
      execute(:create)
      execute(:import_rows, [ROW])
      execute(:insert, ROW.merge(observed_at: "2026-10-26T10:00:00Z"))
      @queue.drain
      storage = KnowledgeSDK::Storage.new(vault_root: @root, database_path: @writer.database.path)
      assert_equal "ok", storage.status["status"]
      @writer.database.with_connection { |db| db.execute("DELETE FROM sde_activity WHERE action='insert'") }
      assert_equal "review", storage.status["status"]
      assert_raises(StructuredDataset::ConsistencyError) do
        KnowledgeSDK::DatasetOperations.new(@writer.insert_log).verify_history!(@root, @session.graph.audit_log, @queue)
      end
    end
  end

  def test_crash_matrix_and_replay
    fixture do
      crash(KnowledgeSDK::FileJournal::Record, :prepare_operation) { execute(:create) }
      assert_raises(Blocked) { @writer.list }
      @session.recover!
      assert_empty @writer.list
      crash(KnowledgeGraph::Transaction, :atomic_write) { execute(:create) }
      assert_raises(Blocked) { @writer.list }
      crash(KnowledgeGraph::AuditLog, :append_once) { @session.recover! }
      @session.recover!
      original = execute(:create)
      assert original.replayed
      assert File.file?(File.join(@root, original.value.fetch("graph_path")))
      assert_equal 1, @writer.list.length
      row = execute(:insert, ROW).value
      schema = { slug: "weight", name: "Weight", kind: "weight", purpose: "Track body weight", sensitivity: "private",
                 columns: original.value.fetch("columns") + [{ name: "device", type: "TEXT" }] }
      [
        [:update, [row["row_id"], { weight_kg: 76.0 }]],
        [:migrate, [schema]],
        [:delete, [row["row_id"]]],
        [:import_rows, [[ROW, ROW.merge(weight_kg: 80.0)]]]
      ].each do |action, args|
        crash(KnowledgeGraph::Transaction, :recover!, after: false) { execute(action, *args) }
        assert_raises(Blocked) { @writer.query("weight") }
        @session.recover!
        assert execute(action, *args).replayed
      end
      assert_equal 2, @writer.describe("weight")["schema_version"]
      assert_equal [75, 80], @writer.query("weight").map { |r| r["weight_kg"] }.sort
      2.times { @queue.drain }
      assert_equal %w[create insert update migrate delete import], @store.events.map { |e| e.payload["action"] }
      assert_equal 6, @writer.activity_records.size
      assert_empty KnowledgeSDK::Storage.new(vault_root: @root).status["issues"]
    end
  end

  def test_admin_import_replay_and_reused_id
    fixture do
      execute(:create)
      csv = File.join(@dir, "measurements.csv")
      File.write(csv, "observed_at,weight_kg\n2026-10-25T10:00:00Z,71\n2026-10-26T10:00:00Z,72\n")
      import = -> { @session.import("weight", path: csv, operation_id: "batch") }
      assert_equal 2, import.call.value["inserted"]
      assert import.call.replayed
      File.open(csv, "a") { |f| f.puts "2026-10-27T10:00:00Z,73" }
      assert_raises(StructuredDataset::ConsistencyError) { import.call }
      assert_equal 2, @writer.query("weight").size
      execute(:update_matching_ids, identifier: "weight_kg", ids: [71, 72], values: { notes: "verified" })
      assert_equal ["verified"], @writer.query("weight").map { |r| r["notes"] }.uniq
      execute(:replace, match: { weight_kg: 71 }, values: ROW)
      assert_equal [72, 75], @writer.query("weight").map { |r| r["weight_kg"] }.sort
      execute(:evolve, match: { weight_kg: 75 }, close_values: { notes: "closed" }, values: ROW.merge(weight_kg: 81))
      assert_equal 3, @writer.query("weight").size
    end
  end

  def test_receipt_tampering_and_missing_journal_block_access
    fixture do
      result = execute(:create)
      audit = @session.graph.audit_log.find(result.audit_id)
      receipt = File.join(@root, KnowledgeSDK::RUNTIME_PATH, "receipts", audit["fingerprint"] + ".json")
      File.open(receipt, "a") { |f| f.write(" ") }
      assert_raises(StructuredDataset::ConsistencyError) { execute(:create) }
      crash(KnowledgeGraph::Transaction, :recover!, after: false) { execute(:insert, ROW) }
      journal = Dir.glob(File.join(@dir, "*.journal")).fetch(0)
      File.rename(journal, journal + ".held")
      assert_raises(Blocked) { @session.recover! }
      assert_raises(Blocked) { @writer.query("weight") }
      File.rename(journal + ".held", journal)
      @session.recover!
      assert_equal 1, @writer.query("weight").size
    end
  end

  def test_competing_readers_and_pending_restart
    fixture do
      execute(:create)
      gateway, agent = build_gateway(@root)
      reader = StructuredDataset::Reader.new(vault_root: @root, database_path: @writer.database.path)
      graph = KnowledgeGraph::GraphReader.new(vault_root: @root)
      assert_empty reader.query("weight")
      assert invoke(gateway, agent, "kg.entities.search", { "query" => "Weight" }).success?
      check = lambda do
        assert_raises(Blocked) { reader.query("weight") }
        assert_raises(Blocked) { graph.search("Weight") }
        assert_raises(Blocked) { KnowledgeSDK::Storage.new(vault_root: @root).plan }
        code, output, error = run_cli(@root, "dataset", "query", "weight")
        assert_equal 2, code
        assert_empty output
        assert_includes error, "storage_recovery_required"
        response = invoke(gateway, agent, "kg.entities.search", { "query" => "Weight" })
        refute response.success?
        assert_empty response.payload
      end
      started = Queue.new
      release = Queue.new
      writer = Thread.new do
        KnowledgeSDK::StorageGate.write(@root) do
          started << true
          release.pop
        end
      end
      started.pop
      begin
        check.call
      ensure
        release << true
        writer.value
      end
      crash(KnowledgeGraph::Transaction, :recover!, after: false) { execute(:insert, ROW) }
      check.call
      @session.recover!
      assert_equal 1, reader.query("weight").size
    end
  end

  def test_finance_batch_preserves_approval_and_child_ids
    fixture(finance: true) do
      @graph, @datasets = @session.graph, @writer
      @finance = KnowledgeFinance::Proposals.new(vault_root: @root, dataset_engine: @writer, clock: -> { NOW })
      rows = [event("BUY", date: "2026-01-01", quantity: "7", price: "100"),
              event("BUY", date: "2026-01-02", quantity: "2", price: "99")]
      result = @finance.rows(dataset: "finance_events", rows: rows, arguments: args(JSON.generate(rows)))
      refute_equal "executed", submit_finance(result, approve: false)["status"]
      # Interrupt the batch itself, after its prerequisite registration.
      skip "requires fork" unless Process.respond_to?(:fork)
      pid = fork do
        @queue.define_singleton_method(:enqueue) do |plan|
          Process.kill("KILL", Process.pid) if plan.dig("event", "payload", "action") == "import"
          super(plan)
        end
        submit_finance(result)
        exit! 1
      end
      assert_equal Signal.list.fetch("KILL"), Process.wait2(pid).last.termsig
      restart
      assert_raises(Blocked) { @writer.query("finance_events") }
      @session.recover!
      @graph, @datasets = @session.graph, @writer
      receipt = submit_finance(result, approve: false)
      assert_equal "executed", receipt["status"], receipt.inspect
      assert_equal 2, @writer.query("finance_events").map { |row| row.fetch("intent_id") }.uniq.size
      @queue.drain
      assert_equal 1, @store.events.count { |e| e.payload["action"] == "import" }
      assert_empty KnowledgeSDK::Storage.new(vault_root: @root).status["issues"]
    end
  end
end
