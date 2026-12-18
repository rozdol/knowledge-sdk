# frozen_string_literal: true

require_relative "operation_recovery_test"

class RuntimeRecoveryMatrix < OperationRecoveryTest
  # The remaining inherited cases target file-specific receipt paths and hooks.
  undef_method :test_registration_boundaries_before_and_after_each_publication, :test_crash_matrix_and_replay,
    :test_receipt_tampering_and_missing_journal_block_access, :test_admin_import_replay_and_reused_id

  def fixture(finance: false)
    prior = KnowledgeSDK.config_path
    super(finance: finance) do
      KnowledgeSDK.config_path = File.join(@dir, "config.yml")
      @migration = KnowledgeSDK::Runtime::Migration.new(vault_root: @root)
      @migration.activate(writers_stopped: true)
      yield
      @migration.verify
    end
  ensure
    KnowledgeSDK.config_path = prior
  end

  def test_runtime_registration
    journal = KnowledgeSDK::FileJournal::Record
    stages = [[journal, :prepare_operation], [KnowledgeGraph::Transaction, :atomic_write],
      [KnowledgeSDK::Runtime::Persistent, :commit], [KnowledgeSDK::DatasetOutbox, :enqueue], [journal, :clear]]
    stages.product([false, true]).each do |(target, method), after|
      fixture do
        crash(target, method, after: after) { execute(:create) }
        2.times { @session.recover! }
        assert_equal method != :prepare_operation, !!execute(:create).replayed
        assert_equal 1, @writer.list.size
        assert_equal 2, @migration.verify.fetch("receipts")
        assert_equal 2, @session.graph.audit_log.events.count { |e| !e["replayed"] && e["result"] == "success" }
        2.times { @queue.drain }
        assert_equal ["create"], @store.events.map { |e| e.payload["action"] }
      end
    end
  end
end
