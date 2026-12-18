# frozen_string_literal: true

require_relative "knowledge_sdk"
require_relative "knowledge_sdk/storage_gate"
require_relative "knowledge_graph/version"
require_relative "knowledge_graph/errors"
require_relative "knowledge_graph/intent"
require_relative "knowledge_graph/intents"
require_relative "knowledge_graph/result"
require_relative "knowledge_graph/hooks/hook_bus"
require_relative "knowledge_graph/executor/dispatcher"
require_relative "knowledge_graph/executor/transaction"
require_relative "knowledge_sdk/file_journal"
require_relative "knowledge_graph/executor/executor"
require_relative "knowledge_sdk/runtime"
require_relative "knowledge_graph/audit/receipt_store"
require_relative "knowledge_graph/audit/audit_log"
require_relative "knowledge_graph/storage/markdown_document"
require_relative "knowledge_graph/storage/yaml_writer"
require_relative "knowledge_graph/storage/schema_registry"
require_relative "knowledge_graph/storage/repository"
require_relative "knowledge_graph/storage/id_generator"
require_relative "knowledge_graph/validation/external_validator"
require_relative "knowledge_graph/entities/entity_manager"
require_relative "knowledge_graph/graph/relationship_registry"
require_relative "knowledge_graph/graph/relationship_manager"
require_relative "knowledge_graph/identity/identity_resolver"
require_relative "knowledge_graph/identity/identity_manager"
require_relative "knowledge_graph/graph_reader"
require_relative "knowledge_graph/engine"
require_relative "knowledge_graph/cli/intent_factory"
require_relative "knowledge_extraction"
require_relative "knowledge_intelligence"
require_relative "knowledge_planning"
require_relative "agent_platform"
require_relative "knowledge_orchestration"
require_relative "knowledge_sdk/dataset_outbox"
require_relative "knowledge_activity"
require_relative "structured_dataset"
require_relative "knowledge_capture"
require_relative "knowledge_analysis"
require_relative "knowledge_graph/chat"
require_relative "knowledge_graph/cli/chat_cli"
require_relative "knowledge_graph/cli/cli"
require_relative "knowledge_finance"
require_relative "knowledge_sdk/dataset_operations"
require_relative "knowledge_sdk/storage_lifecycle"
require_relative "knowledge_sdk/storage_pilot"
require_relative "knowledge_sdk/local_migration"
require_relative "knowledge_sdk/history_indexes"
require_relative "knowledge_sdk/graph_index"
require_relative "knowledge_sdk/graph_index/candidates"
require_relative "knowledge_sdk/graph_index/dashboard"
require_relative "knowledge_sdk/index_reads"

module KnowledgeGraph
end

KnowledgeSDK::StorageGate.guard(KnowledgeGraph::GraphReader, KnowledgeGraph::GraphReader.public_instance_methods(false))
KnowledgeSDK::StorageGate.guard(KnowledgeGraph::Repository, %i[find resolve find_by_path each_record markdown_paths])
KnowledgeSDK::StorageGate.guard(StructuredDataset::Reader, [:with_consistent_read])
KnowledgeSDK::StorageGate.guard(StructuredDataset::Engine,
  StructuredDataset::ReadOperations.public_instance_methods(false) - [:schema_history] +
  %i[create insert replace update delete explain migrate migrate_medication_schedules evolve update_matching_ids import_rows append_finance])
KnowledgeSDK::StorageGate.guard(KnowledgeSDK::Storage, %i[status plan backup verify], :@root)
KnowledgeSDK::StorageGate.guard(KnowledgeCapture::Store, %i[all latest find])
KnowledgeSDK::StorageGate.guard(KnowledgeActivity::Timeline, KnowledgeActivity::Timeline.public_instance_methods(false))
KnowledgeSDK::StorageGate.guard(KnowledgeFinance::Service, KnowledgeFinance::Service.public_instance_methods(false) - %i[engine catalog clock])
KnowledgeSDK::StorageGate.guard(KnowledgeGraph::ReceiptStore, [:fetch])
KnowledgeSDK::StorageGate.guard(KnowledgeGraph::AuditLog, %i[events each_event find record append_once])
KnowledgeSDK::StorageGate.guard(StructuredDataset::Database, %i[with_read_connection with_connection])
KnowledgeSDK::StorageGate.guard(KnowledgeOrchestration::EventStore, %i[events fetch], :@vault_root)

KnowledgeSDK.autoload :SemanticIndex, File.expand_path("knowledge_sdk/semantic_index", __dir__)
