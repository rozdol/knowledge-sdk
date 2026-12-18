# frozen_string_literal: true

require_relative "graph_sync_test"
require_relative "dataset/operation_recovery_test"

class GraphSyncTest
  def test_sync_matrix
    fixture do
      enable
      %i[copy delete insert generation pointer_before pointer_after].each_with_index do |stage, n|
        before = @index.verify
        @note.write("new value #{n}")
        child = fork do
          stop = ->(point) { Process.kill("KILL", Process.pid) if point == stage }
          IO.singleton_class.prepend(Module.new do
            define_method(:copy_stream) { |*args| super(*args).tap { stop.call(:copy) } }
          end)
          Index.const_get(:Projection).prepend(Module.new do
            define_method(:remove) { |path| super(path).tap { stop.call(:delete) } }
            define_method(:insert) { |*args| super(*args).tap { stop.call(:insert) } }
          end)
          File.singleton_class.prepend(Module.new do
            define_method(:rename) do |from, to|
              pointer = to.to_s.end_with?("/current.json")
              stop.call(:pointer_before) if pointer
              super(from, to).tap { stop.call(pointer ? :pointer_after : :generation) }
            end
          end)
          @index.sync
          exit! 1
        end
        assert_equal Signal.list.fetch("KILL"), Process.wait2(child).last.termsig
        active = JSON.parse(@directory.join("current.json").read).fetch("active")
        assert_equal stage == :pointer_after, active["generation"] != before["generation"]
        assert_equal stage == :pointer_after ? "ok" : "stale", @index.status["status"]
        assert_equal "ok", @index.sync["status"]
        assert_equal @index.status, @index.sync
        parity
      end
      @note.write("during read")
      @index.sync
      assert_raises(Index::Error) do
        @index.send(:with_snapshot) do
          Thread.new { @note.write("after read"); @index.sync }.value
        end
      end
      parity
      with_schema_vault do |second|
        create_base_entities(second)
        other = Index.new(vault_root: second)
        other.sync
        assert_equal "ok", other.verify["status"]
        File.write(File.join(second, "elsewhere.md"), "x")
        assert_equal "stale", other.status["status"]
        assert_equal "ok", @index.status["status"]
      end
    end
  end
end

class OperationRecoveryTest
  def test_p0_sync_matrix
    saved = KnowledgeSDK.config_path
    override = KnowledgeSDK.instance_variable_get(:@dataset_path_override)
    KnowledgeSDK.dataset_path_override = nil
    [[KnowledgeGraph::Transaction, :atomic_write], [KnowledgeGraph::AuditLog, :append_once],
     [KnowledgeSDK::DatasetOutbox, :enqueue], [KnowledgeSDK::FileJournal::Record, :clear],
     [KnowledgeSDK::GraphIndex, :reconcile]].each do |target, method|
      fixture do
        root = Pathname.new(@root).realpath
        KnowledgeSDK.config_path = File.join(@dir, "config.yml")
        opts = { "dataset_db" => KnowledgeSDK.dataset_path(root).realpath.to_s, "sync" => "after_commit" }
        File.write(KnowledgeSDK.config_path, YAML.dump("graph_reads" => { root.to_s => opts }))
        index = KnowledgeSDK::GraphIndex.new(vault_root: root)
        initial = index.build
        crash(target, method) { execute(:create) }
        if KnowledgeSDK::StorageGate.marker(root).exist?
          assert_raises(KnowledgeSDK::StorageGate::Unavailable) { index.sync }
        end
        @session.recover!
        assert_equal "ok", index.status["status"]
        refute_equal initial, index.status
        assert execute(:create).replayed
        assert_equal 1, @writer.list.size
        2.times { @queue.drain }
        assert_equal ["create"], @store.events.map { |event| event.payload["action"] }
        assert_equal 2, @session.graph.audit_log.events.count { |e| e["result"] == "success" && !e["replayed"] }
        assert_equal index.status, index.sync
      end
    end
  ensure
    KnowledgeSDK.config_path = saved
    KnowledgeSDK.dataset_path_override = override
  end
end
