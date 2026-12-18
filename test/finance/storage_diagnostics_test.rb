# frozen_string_literal: true

require_relative "test_support"

class FinanceStorageDiagnosticsTest < Minitest::Test
  include FinanceTestSupport

  def test_batch_children_share_a_receipt_and_import_activity
    with_finance do |root|
      post_events([event("BUY", date: "2026-01-01", quantity: "7", price: "100"),
                   event("BUY", date: "2026-01-02", quantity: "2", price: "99")])
      storage = KnowledgeSDK::Storage.new(vault_root: root)
      assert_empty storage.status["issues"]
      fingerprint = KnowledgeGraph::AuditLog.new(vault_root: root).events.last.fetch("fingerprint")
      File.delete(File.join(root, KnowledgeSDK::RUNTIME_PATH, "receipts", "#{fingerprint}.json"))
      assert_equal({ "missing_receipt" => 2 }, storage.status["issues"])
    end
  end
end
