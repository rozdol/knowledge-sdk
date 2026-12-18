# frozen_string_literal: true

# Separate from the normal suite because each case starts a real child process.
require_relative "operation_recovery_test"

class OperationRecoveryTest
  def test_expanded_dataset_fault_matrix
    journal = KnowledgeSDK::FileJournal::Record
    stages = [[journal, :publish], [journal, :prepare_operation], [KnowledgeGraph::Transaction, :atomic_write],
              [KnowledgeGraph::AuditLog, :append_once], [KnowledgeSDK::DatasetOutbox, :enqueue], [journal, :clear]]
    sql = ENV["KG_TEST_GROUP_A"] == "1"
    if sql
      stages[2, 2] = [[KnowledgeGraph::Transaction, :commit_runtime], [KnowledgeSDK::Runtime::Persistent, :commit]]
    end
    actions = %i[insert update delete migrate import_rows replace evolve update_matching_ids]
    actions.product(stages, [false, true]).each do |action, (target, method), after|
      fixture do
        original = execute(:create).value
        if sql
          KnowledgeSDK.config_path = File.join(@dir, "config.yml")
          KnowledgeSDK::Runtime::Migration.new(vault_root: @root).activate(writers_stopped: true)
        end
        row = @session.execute(:insert, "weight", ROW, operation_id: "seed").value
        schema = { slug: "weight", name: "Weight", kind: "weight", purpose: "Track body weight", sensitivity: "private",
                   columns: original.fetch("columns") + [{ name: "device", type: "TEXT" }] }
        operation = lambda do
          case action
          when :insert then execute(action, ROW.merge(weight_kg: 76))
          when :update then execute(action, row.fetch("row_id"), { weight_kg: 76 })
          when :delete then execute(action, row.fetch("row_id"))
          when :migrate then execute(action, schema)
          when :import_rows then execute(action, [ROW, ROW.merge(weight_kg: 76)])
          when :replace then execute(action, match: { weight_kg: 75 }, values: ROW.merge(weight_kg: 76))
          when :evolve then execute(action, match: { weight_kg: 75 }, close_values: { notes: "closed" }, values: ROW.merge(weight_kg: 76))
          when :update_matching_ids then execute(action, identifier: "weight_kg", ids: [75], values: { notes: "verified" })
          end
        end
        crash(target, method, after: after, &operation)
        @session.recover!
        @session.recover!
        committed = !%i[publish prepare_operation].include?(method)
        assert_equal committed, !!operation.call.replayed, [action, method, after].inspect
        assert operation.call.replayed
        rows = @writer.query("weight")
        expected = { insert: [75, 76], update: [76], delete: [], migrate: [75], import_rows: [75, 75, 76],
                     replace: [76], evolve: [75, 76], update_matching_ids: [75] }
        assert_equal expected.fetch(action), rows.map { |r| r["weight_kg"] }.sort
        assert_equal "verified", rows.first["notes"] if action == :update_matching_ids
        assert_equal 2, @writer.describe("weight")["schema_version"] if action == :migrate
        2.times { @queue.drain }
        assert_equal 3, @store.events.size, action.inspect
        KnowledgeSDK::DatasetOperations.new(@writer.insert_log).verify_history!(
          Pathname.new(@root), @session.graph.audit_log, @queue
        )
      end
    end
  end
end
