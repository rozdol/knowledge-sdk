# frozen_string_literal: true

require_relative "runtime_migration_test"

class RuntimeSwitchFaultMatrix < RuntimeMigrationTest
  def kill_at(target, method, occurrence: 1, after: true, &operation)
    pid = fork do
      target.prepend(Module.new do
        define_method(method) do |*args, **kw, &block|
          occurrence -= 1
          kill = occurrence.zero?
          Process.kill("KILL", Process.pid) if kill && !after
          result = kw.empty? ? super(*args, &block) : super(*args, **kw, &block)
          Process.kill("KILL", Process.pid) if kill
          result
        end
      end)
      operation.call
      exit! 2
    end
    assert_equal Signal.list.fetch("KILL"), Process.wait2(pid).last.termsig, method
  end

  def test_checkpoints
    [1, 2].each do |n|
      fixture do
        kill_at(Runtime::Migration, :checkpointed, occurrence: n) { @migration.prepare }
        assert_equal n, @migration.prepare["reused_batches"]
        assert @engine.execute(@intent).replayed
        assert_equal [2, 1], activate.values_at("attempts", "receipts")
      end
    end
  end

  def test_switch_renames
    # switching, database, old receipts, fence, old audit, fence, marker, active.
    (1..8).each do |n|
      fixture do
        @migration.prepare
        kill_at(File.singleton_class, :rename, occurrence: n) { activate }
        assert_raises(Runtime::Error) { @engine.audit_log.events } if n < 8
        assert_equal [1, 1], activate.values_at("attempts", "receipts")
        assert @engine.execute(@intent).replayed
        assert_equal [2, 1], @migration.verify.values_at("attempts", "receipts")
      end
    end
  end

  def test_sql_transaction_and_lost_ack
    fixture do
      activate
      kill_at(Runtime::Persistent.singleton_class, :insert) { @engine.execute(capture(2)) }
      assert_raises(KnowledgeSDK::StorageGate::Unavailable) { @migration.verify }
      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      @engine.recover_pending!
      elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started
      puts "P0 recovery ms #{(elapsed * 1000).round(2)}" if ENV["KG_TIMINGS"]
      assert_equal [2, 2], @migration.verify.values_at("attempts", "receipts")
      assert @engine.execute(capture(2)).replayed
    end
  end

  def test_damaged_checkpoint
    fixture do
      @migration.prepare
      db = SQLite3::Database.new(@authority.home.join("stage.sqlite3").to_s)
      db.execute("UPDATE a_audit SET raw = X'00'")
      db.close
      assert_raises(Runtime::Error) { activate }
      assert_nil @authority.state
      assert @engine.execute(@intent).replayed
    end
  end

  def test_lost_receipt
    fixture do
      activate
      db = SQLite3::Database.new(@authority.db.to_s)
      db.execute("DELETE FROM a_receipts")
      db.close
      assert_raises(Runtime::Error) { @engine.execute(@intent) }
      assert_raises(Runtime::Error) { @migration.verify }
    end
  end

  def test_p0_decisions
    [KnowledgeSDK::FileJournal::Record, Runtime::Persistent].each do |target|
      method = target == Runtime::Persistent ? :commit : :decide
      [false, true].each do |after|
        fixture do
          activate
          kill_at(target, method, after: after) { @engine.execute(capture(2)) }
          assert_raises(KnowledgeSDK::StorageGate::Unavailable) { @engine.audit_log.events }
          committed = method == :commit || after
          if committed
            kill_at(Runtime::Persistent, :commit) { @engine.recover_pending! }
            assert_raises(KnowledgeSDK::StorageGate::Unavailable) { @migration.verify }
          end
          2.times { @engine.recover_pending! }
          assert_equal committed, @engine.execute(capture(2)).replayed
          assert_equal 2, @migration.verify["receipts"]
          ids = @engine.audit_log.events.map { |e| e.fetch("id") }
          assert_equal ids.uniq, ids
        end
      end
    end
  end
end
