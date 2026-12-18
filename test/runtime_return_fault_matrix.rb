# frozen_string_literal: true

require_relative "runtime_rollback_test"

class RuntimeRollbackTest
  def interrupt_return(number, after)
    pid = fork do
      @migration.singleton_class.prepend(Module.new do
        define_method(:relocate) do |from, to|
          number -= 1
          Process.kill("KILL", Process.pid) if !after && number.zero?
          super(from, to)
          Process.kill("KILL", Process.pid) if after && number.zero?
        end
      end)
      rollback
      exit! 2
    end
    assert_equal Signal.list.fetch("KILL"), Process.wait2(pid).last.termsig
  end

  def test_return_matrix
    [false, true].product((1..9).to_a, [false, true]).each do |changed, n, after|
      fixture do
        if changed
          @engine.execute(KnowledgeGraph::CreateCapture.new(kind: "idea", title: "Second",
            body: "Synthetic body", source: "test", captured_at: "2026-08-06T12:01:00Z"))
        end
        events = @engine.audit_log.events
        interrupt_return(n, after)
        unless n == 9 && after
          assert_raises(Runtime::Error) { @engine.audit_log.events }
          assert_raises(Runtime::Error) { @migration.activate(writers_stopped: true) }
        end
        assert_equal "files", @migration.rollback(writers_stopped: true)["mode"]
        assert_equal events, @engine.audit_log.events
        assert_equal events.size, Runtime.compare(vault_root: @root)["receipts"]
        assert_equal "\xff".b, @a.dir.join("receipts/unknown.bin").binread
        assert @engine.execute(@intent).replayed
      end
    end
  end

  def test_repeat_crash_and_foreign_writer
    fixture do
      interrupt_return(1, true)
      interrupt_return(2, true)
      foreign = @a.dir.join("receipts/foreign")
      foreign.write("preserve")
      assert_raises(Runtime::Conflict) { rollback }
      assert_equal "preserve", foreign.read
      assert_equal "returning", @a.state.fetch("phase")
    end
  end
end
