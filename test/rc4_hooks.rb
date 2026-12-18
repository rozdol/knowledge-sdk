# frozen_string_literal: true

require_relative "dataset/test_support"

class RC4HooksTest < Minitest::Test
  KEY = "synthetic-rc4-only" * 2

  def setup
    @old = KnowledgeSDK.config_path
    @home = Dir.mktmpdir("kg-rc4-hooks-")
    KnowledgeSDK.config_path = File.join(@home, "config.yml")
  end

  def teardown
    KnowledgeSDK.config_path = @old
    FileUtils.remove_entry_secure(@home)
  end

  def reject_once(engine, root, method)
    first = true
    original = Dir.glob(File.join(root, "**/*.md")).sort
    engine.on(:before_commit) do |context|
      next unless first
      first = false
      tx = context.transaction
      path = tx.changed_paths.grep(/\.md\z/).fetch(0)
      assert tx.read(path).frozen?
      reader = Thread.new do
        KnowledgeSDK::StorageGate.read(root) { :entered }
      rescue KnowledgeSDK::StorageGate::Unavailable
        :blocked
      end
      assert_equal :blocked, reader.value
      before = tx.changed_paths
      method == :write ? tx.write(path, "invalid candidate") : tx.delete(path)
      assert_equal before, tx.changed_paths
    end
    error = assert_raises(KnowledgeGraph::TransactionError) { yield }
    assert_match(/write set changed after validation/, error.message)
    KnowledgeSDK::StorageGate.read(root) do
      assert_equal original, Dir.glob(File.join(root, "**/*.md")).sort
      assert_empty Dir.glob(File.join(root, ".knowledge/runtime/receipts/*.json"))
    end
  end

  def test_same_path_replacement_during_capture_commit
    with_vault do |root|
      journal = KnowledgeSDK::FileJournal.new(directory: @home, key: KEY)
      graph = KnowledgeGraph::Engine.new(vault_root: root, transaction_factory: journal)
      intent = KnowledgeGraph::CreateCapture.new(kind: "idea", title: "Test", body: "Synthetic",
                                                source: "test", captured_at: "2026-08-06T12:00:00Z")
      reject_once(graph, root, :write) { graph.execute(intent) }
      refute graph.execute(intent).replayed
      assert graph.execute(intent).replayed
      assert_equal 1, Dir.glob(File.join(root, "Captures/*.md")).size
    end
  end

  def test_deletion_during_nested_registration_rolls_back_sql
    with_schema_vault do |root|
      log = KnowledgeSDK::DatasetInsertLog.new(database: dataset_engine(root).database, vault_root: root, key: KEY)
      log.install!
      KnowledgeSDK::DatasetOperations.new(log).install!
      writer = StructuredDataset::Engine.new(vault_root: root, insert_commit_key: KEY)
      session = KnowledgeSDK::DatasetSession.new(vault_root: root, writer: writer, directory: @home, key: KEY)
      # Inject into the built-in registration engine. A custom engine disables the P0 path.
      graph = writer.instance_variable_get(:@graph_engine)
      create = -> { session.execute(:create, "weight", operation_id: "rc4-create") }
      reject_once(graph, root, :delete, &create)
      session.recover!
      assert_empty writer.list
      refute create.call.replayed
      assert create.call.replayed
      assert_equal 1, writer.list.size
    end
  end
end
