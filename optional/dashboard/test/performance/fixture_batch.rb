# frozen_string_literal: true

module DashboardPerformance
  # Test-only fixture construction through the existing Engine extension seam.
  # One immutable batch stages ordinary entity/relationship/Capture handlers and validates the
  # complete candidate once, with normal receipts, concurrency, commit and audit.
  # Never registered in a product Engine, Gateway, CLI or installed companion.
  class FixtureBatch < KnowledgeGraph::Intent
    field :entries
  end

  def self.stage_fixture(engine, intents)
    dispatcher = engine.instance_variable_get(:@dispatcher)
    # Every relationship handler in a batch reads the same committed base. Pin
    # that repository for fixture setup instead of reparsing it for each edge.
    relationship_handler = dispatcher.instance_variable_get(:@handlers).fetch(KnowledgeGraph::AddRelationship).receiver
    registry = KnowledgeGraph::SchemaRegistry.new(vault_root: engine.vault_root)
    repository = KnowledgeGraph::Repository.new(vault_root: engine.vault_root, registry: registry)
    relationship_handler.define_singleton_method(:repository) { repository }
    engine.register(FixtureBatch) do |batch, context|
      batch.entries.each do |attributes|
        fields = attributes.dup
        type = fields.delete(:intent_type)
        klass = { "CreateEntity" => KnowledgeGraph::CreateEntity, "CreateCapture" => KnowledgeGraph::CreateCapture, "AddRelationship" => KnowledgeGraph::AddRelationship }.fetch(type)
        dispatcher.dispatch(klass.new(**fields), context)
      end
      { count: batch.entries.length }
    end
    engine.execute(FixtureBatch.new(entries: intents.map(&:to_h)))
  ensure
    relationship_handler.singleton_class.send(:remove_method, :repository) if relationship_handler && relationship_handler.singleton_class.instance_methods(false).include?(:repository)
  end
end
