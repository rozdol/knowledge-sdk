# frozen_string_literal: true

require_relative "test_helper"

class FileJournalTest < Minitest::Test
  def setup
    @base = Dir.mktmpdir
    @root = File.join(@base, "vault")
    @dir = File.join(@base, "private")
    [@root, @dir].each { |path| Dir.mkdir(path, 0o700) }
    @factory = KnowledgeSDK::FileJournal.new(directory: @dir, key: "k" * 32)
    @intent = KnowledgeGraph::ArchiveEntity.new(entity_id: "person_1")
    @file = File.join(@root, "note.md")
    File.binwrite(@file, "old\xff".b)
    File.chmod(0o640, @file)
  end

  def teardown
    FileUtils.remove_entry(@base)
  end

  def engine(factory = @factory, &handler)
    instance = KnowledgeGraph::Engine.new(vault_root: @root, validator: ->(_) {}, transaction_factory: factory)
    instance.register(KnowledgeGraph::ArchiveEntity, &handler)
  end

  def crash(point)
    pid = fork do
      factory = lambda do |root|
        tx = @factory.call(root)
        if point == :committed
          tx.instance_variable_get(:@journal).define_singleton_method(:clear) { Process.kill("KILL", Process.pid) }
        else
          tx.instance_variable_set(:@after_apply, ->(_, count) { Process.kill("KILL", Process.pid) if count == point })
        end
        tx
      end
      engine(factory) do |_, context|
        context.transaction.write("nested/new.md", "created").delete("note.md")
        "ok"
      end.execute(@intent)
      exit! 1
    end
    assert_equal Signal.list.fetch("KILL"), Process.wait2(pid).last.termsig
  end

  def test_prepared_recovery_undoes_receipt_creation_and_deletion_before_dispatch
    crash(3)
    refute File.exist?(@file)
    result = engine do |_, _|
      assert_equal "old\xff".b, File.binread(@file)
      assert_equal 0o640, File.stat(@file).mode & 0o777
      refute File.exist?(File.join(@root, "nested/new.md"))
      "retry"
    end.execute(@intent)
    assert_equal "retry", result.value
    assert_empty Dir.children(@dir)
  end

  def test_committed_recovery_reinstates_missing_receipt_and_replays
    crash(:committed)
    receipt = Dir.glob(File.join(@root, ".knowledge/runtime/receipts/*.json")).fetch(0)
    File.delete(receipt)
    assert_raises(KnowledgeSDK::StorageGate::Unavailable) { KnowledgeSDK::Runtime.compare(vault_root: @root) }
    instance = engine { flunk "duplicate dispatch" }
    2.times { assert instance.execute(@intent).replayed }
    report = KnowledgeSDK::Runtime.compare(vault_root: @root)
    assert_equal 1, report.fetch("receipts")
    assert_equal instance.audit_log.events.size, report.fetch("attempts")
    refute File.exist?(@file)
    assert_equal "created", File.read(File.join(@root, "nested/new.md"))
    assert_empty Dir.children(@dir)
  end

  def test_second_crash_during_recovery_is_resumable
    crash(3)
    pid = fork do
      factory = lambda do |root|
        tx = @factory.call(root)
        tx.define_singleton_method(:atomic_write) do |*args|
          super(*args)
          Process.kill("KILL", Process.pid)
        end
        tx
      end
      engine(factory) { flunk }.execute(@intent)
      exit! 1
    end
    assert_equal Signal.list.fetch("KILL"), Process.wait2(pid).last.termsig
    assert_equal "old\xff".b, File.binread(@file)
    refute_empty Dir.children(@dir)
    result = engine { "retried" }.execute(@intent)
    assert_equal "retried", result.value
    refute File.exist?(File.join(@root, "nested/new.md"))
    assert_empty Dir.children(@dir)
  end

  def test_lock_excludes_other_writers_even_before_receipt_lookup
    instance = engine { "ok" }
    instance.on(:before_execute) do |_|
      digest = Digest::SHA256.hexdigest(File.realpath(@root))
      path = File.join(Dir.tmpdir, "knowledge-graph-#{digest}.lock")
      File.open(path, "r+") { |file| refute file.flock(File::LOCK_EX | File::LOCK_NB) }
    end
    assert_equal "ok", instance.execute(@intent).value
    assert instance.execute(@intent).replayed
  end

  def test_conflict_retains_plan_and_preserves_foreign_edit
    crash(2)
    path = File.join(@root, "nested/new.md")
    File.write(path, "external")
    assert_raises(KnowledgeGraph::TransactionError) { engine { flunk }.execute(@intent) }
    assert_equal "external", File.read(path)
    refute_empty Dir.children(@dir)
  end

  def test_tampering_blocks_recovery
    crash(1)
    path = Dir.glob(File.join(@dir, "*.journal")).fetch(0)
    File.open(path, "a") { |file| file.write(" ") }
    assert_raises(KnowledgeGraph::TransactionError) { engine { flunk }.execute(@intent) }
    assert File.exist?(path)
  end

  def test_deferred_operation_never_runs
    assert_raises(KnowledgeGraph::TransactionError) do
      engine { |_, context| context.defer { flunk "unexpected SQL" } }.execute(@intent)
    end
    assert_empty Dir.children(@dir)
  end

  def test_failed_decision_restores_original_and_clears_preparation
    factory = lambda do |root|
      tx = @factory.call(root)
      tx.instance_variable_get(:@journal).define_singleton_method(:decide) { raise IOError, "disk full" }
      tx
    end
    assert_raises(KnowledgeGraph::TransactionError) do
      engine(factory) { |_, ctx| ctx.transaction.write("note.md", "replacement"); "ok" }.execute(@intent)
    end
    assert_equal "old\xff".b, File.binread(@file)
    assert_empty Dir.children(@dir)
    assert_empty Dir.glob(File.join(@root, ".knowledge/runtime/receipts/*.json"))
  end

  def test_conflicting_permissions_prevent_recovery_before_any_repair
    crash(2)
    File.chmod(0o600, File.join(@root, "nested/new.md"))
    assert_raises(KnowledgeGraph::TransactionError) { engine { flunk }.execute(@intent) }
    assert_equal 1, Dir.glob(File.join(@root, ".knowledge/runtime/receipts/*.json")).length
  end

  def test_nested_execution_fails_without_deadlock
    assert_raises(KnowledgeGraph::TransactionError) do
      engine { engine { flunk }.execute(@intent) }.execute(@intent)
    end
    assert_empty Dir.children(@dir)
  end

  def test_rejects_vault_local_state
    assert_raises(KnowledgeGraph::TransactionError) { @factory.call(@base) }
  end
end
