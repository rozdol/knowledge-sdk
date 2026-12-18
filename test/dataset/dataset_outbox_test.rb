# frozen_string_literal: true

require_relative "test_support"

class DatasetOutboxTest < Minitest::Test
  Error = KnowledgeGraph::TransactionError
  Bus = KnowledgeOrchestration::EventBus
  Store = KnowledgeOrchestration::EventStore
  KEY = "synthetic-insert" * 3

  def fixture
    with_schema_vault do |root|
      Dir.mktmpdir do |dir|
        @root = root
        @dir = dir
        db = dataset_engine(root)
        db.create("weight")
        KnowledgeSDK::DatasetInsertLog.new(database: db.database, vault_root: root, key: KEY).install!
        @intent = KnowledgeGraph::InsertWeightMeasurement.new(
          observed_at: "2026-08-02T09:30:00Z", weight_kg: 82.3,
          source: "synthetic", observation_id: "obs_test", intent_id: "intent_test"
        )
        restart
        yield
      end
    end
  end

  def restart
    @writer = StructuredDataset::Engine.new(vault_root: @root, insert_commit_key: KEY)
    @store = Store.new(vault_root: @root)
    @bus = Bus.new(store: @store, vault_root: @root)
    @queue = KnowledgeSDK::DatasetOutbox.new(vault_root: @root, directory: @dir, key: "q" * 32, event_bus: @bus)
    @factory = factory(@queue)
  end

  def factory(outbox)
    KnowledgeSDK::FileJournal.new(directory: @dir, key: "j" * 32, insert_log: @writer.insert_log, outbox: outbox)
  end

  def submit(factory = @factory)
    graph = KnowledgeGraph::Engine.new(vault_root: @root, transaction_factory: factory)
    StructuredDataset::IntentHandler.new(
      dataset_engine: @writer, proposal_id: "proposal_test",
      approval: { "approval_id" => "approval_test", "actor_id" => "test" }
    ).attach(graph)
    graph.execute(@intent)
  end

  def killed(&block)
    skip "requires fork" unless Process.respond_to?(:fork)
    pid = fork do
      block.call
      exit! 1
    end
    assert_equal Signal.list.fetch("KILL"), Process.wait2(pid).last.termsig
  end

  def test_committed_event_is_queued_once_after_crash_before_queue_cleanup
    fixture do
      @bus.subscribe(id: "one") { flunk }
      killed do
        @queue.define_singleton_method(:enqueue) do |plan|
          super(plan)
          Process.kill("KILL", Process.pid)
        end
        submit
      end
      restart
      calls = []
      @bus.subscribe(id: "one") { |event, replay:| calls << [event.id, replay] }
      @bus.subscribe(id: "late") { flunk }
      assert_raises(Error) { submit(factory(nil)) }
      assert submit.replayed
      assert_equal 1, @queue.status.size
      assert_empty @store.events
      2.times { @queue.drain }
      event = @store.events.fetch(0)
      assert_equal "DatasetChanged", event.type
      assert_equal [[event.id, false]], calls
      assert_equal 1, @store.events.size
      assert_equal "delivered", @queue.status.first["attempts"].first["status"]
      refute_includes JSON.generate(event.to_h), "82.3"
      assert_equal @writer.query("weight").first["row_id"], event.payload["row_id"]
    end
  end

  def test_precommit_crash_cannot_enqueue
    fixture do
      killed do
        wrapped = lambda do |root|
          tx = @factory.call(root)
          tx.instance_variable_get(:@journal).define_singleton_method(:prepare_insert) do |*args|
            super(*args)
            Process.kill("KILL", Process.pid)
          end
          tx
        end
        submit(wrapped)
      end
      restart
      assert_raises(KnowledgeSDK::StorageGate::Unavailable) { @queue.drain }
      assert_empty @queue.status
      assert_raises(KnowledgeSDK::StorageGate::Unavailable) { @writer.query("weight") }
      SQLite3::Database.new(@writer.database.path.to_s) { |c| assert_equal 0, c.get_first_value("SELECT count(*) FROM weight") }
      refute submit.replayed
      assert_equal 1, @queue.status.size
    end
  end

  def test_kill_in_handler_requires_reconciliation_and_preserves_other_targets
    fixture do
      @bus.subscribe(id: "a") { Process.kill("KILL", Process.pid) }
      @bus.subscribe(id: "b") { flunk }
      submit
      killed { @queue.drain }
      restart
      received = []
      @bus.subscribe(id: "a") { received << "a" }
      @bus.subscribe(id: "b") { received << "b" }
      item = @queue.drain.first
      assert_equal ["b"], received
      assert_equal %w[unknown delivered], item["attempts"].map { |a| a["status"] }
      args = { event_id: item["event_id"], attempt_id: item["attempts"].first["id"], outcome: "delivered" }
      @queue.reconcile(**args)
      assert_raises(Error) { @queue.reconcile(**args) }
      @queue.drain
      assert_equal ["b"], received
      assert_equal 1, @store.events.size
    end
  end

  def test_failure_does_not_retry_until_resolved
    fixture do
      calls = 0
      @bus.subscribe(id: "failure") do
        calls += 1
        raise "secret" if calls == 1
      end
      submit
      item = @queue.drain.first
      @queue.drain
      assert_equal 1, calls
      refute_includes JSON.generate(item), "secret"
      @queue.reconcile(event_id: item["event_id"], attempt_id: item["attempts"].first["id"], outcome: "retry")
      assert_equal %w[retry delivered], @queue.drain.first["attempts"].map { |a| a["status"] }
      assert_equal 2, calls
    end
  end

  def test_store_append_crash_does_not_duplicate_event
    fixture do
      @bus.subscribe(id: "collector") { flunk }
      submit
      killed do
        @store.define_singleton_method(:append_once) do |event, **options|
          super(event, **options)
          Process.kill("KILL", Process.pid)
        end
        @queue.drain
      end
      restart
      assert_empty @queue.drain.first["attempts"]
      received = []
      @bus.subscribe(id: "collector") { |event| received << event.sequence }
      @queue.drain
      assert_equal [1], received
      assert_equal 1, @store.events.length
    end
  end

  def test_second_worker_cannot_deliver_the_same_attempt
    fixture do
      count = 0
      @bus.subscribe(id: "collector") do
        count += 1
        assert_raises(Error) { @queue.drain }
      end
      submit
      assert_equal "delivered", @queue.drain.first["delivery"]["collector"]
      assert_equal 1, count
    end
  end

  def test_conflicting_store_record_cannot_trigger_a_handler
    fixture do
      @bus.subscribe(id: "collector") { flunk }
      submit
      id = @queue.status.first["event_id"]
      Bus.new(store: @store, vault_root: @root).publish(event_id: id, type: "DatasetChanged", source: "other")
      assert_raises(KnowledgeOrchestration::InvalidEvent) { @queue.drain }
      assert_empty @queue.status.first["attempts"]
      assert_equal 1, @store.events.size
    end
  end

  def test_missing_event_blocks_a_later_subscriber
    fixture do
      @bus.subscribe(id: "collector") { flunk }
      submit
      restart
      assert_equal "pending", @queue.drain.first["delivery"]["collector"]
      File.truncate(File.join(@root, Store::RUNTIME, "events.jsonl"), 0)
      @bus.subscribe(id: "collector") { flunk }
      assert_raises(KnowledgeOrchestration::InvalidEvent) { @queue.drain }
      assert_empty @store.events
    end
  end

  def test_concurrent_processes_and_queue_order
    skip "requires fork" unless Process.respond_to?(:fork)
    fixture do
      reader, writer = IO.pipe
      children = 2.times.map do |index|
        fork do
          writer.close
          reader.read(1)
          restart
          @intent = KnowledgeGraph::InsertWeightMeasurement.new(
            observed_at: "2026-08-02T09:30:00Z", weight_kg: 80.0 + index,
            source: "synthetic", observation_id: "obs_#{index}", intent_id: "intent_#{index}"
          )
          @bus.subscribe(id: "collector") { flunk }
          submit
          exit! 0
        end
      end
      reader.close
      writer.write("xx")
      writer.close
      assert children.map { |pid| Process.wait2(pid).last }.all?(&:success?)
      restart
      calls = []
      @bus.subscribe(id: "collector") { |event| calls << event.id }
      expected = @queue.status.map { |entry| entry["event_id"] }
      2.times { @queue.drain }
      assert_equal 2, expected.uniq.size
      assert_equal expected, calls
      assert_equal [1, 2], @store.events.map(&:sequence)
      assert_equal 2, @writer.query("weight").size
    end
  end

  def test_tampering_blocks_delivery
    fixture do
      submit
      file = Dir.glob(File.join(@dir, "*.outbox")).first
      File.write(file, File.read(file).sub("DatasetChanged", "GraphChanged"))
      assert_raises(Error) { @queue.drain }
      assert_empty @store.events
    end
  end
end
