# frozen_string_literal: true

require "fileutils"
require_relative "test_helper"

class RelationshipManagerTest < Minitest::Test
  PERSON_A = "person_01K1D9VB96W7CS7F4M7K8Q2Z0A"
  PERSON_B = "person_01K1D9VB96W7CS7F4M7K8Q2Z0B"
  RELATIONSHIP_A = "relationship_01K1DEG5AB7ZQ9H4N2VCR8Q4ZA"
  RELATIONSHIP_B = "relationship_01K1DEG5AB7ZQ9H4N2VCR8Q4ZB"
  RUN_ID = "run_01KYQADDKGCXF0H38JFT5EN0CV"

  class SequenceIdGenerator
    def initialize
      @relationship_ids = [RELATIONSHIP_A, RELATIONSHIP_B]
    end

    def generate(prefix)
      return @relationship_ids.shift if prefix == "relationship"

      "#{prefix}_01K1DCC8Q6V4R5T7S2NXB8K4QW"
    end
  end

  def test_crash_in_relationship_replacement_and_recovery
    skip "requires fork" unless Process.respond_to?(:fork)
    with_relationship_vault do |root, engine|
      added = engine.execute(KnowledgeGraph::AddRelationship.new(source: PERSON_A, predicate: "knows", target: PERSON_B))
      intent = KnowledgeGraph::ReplaceRelationship.new(
        relationship_id: added.entity_ids.first, source: PERSON_A, predicate: "friend_of", target: PERSON_B
      )
      Dir.mktmpdir do |dir|
        journal = KnowledgeSDK::FileJournal.new(directory: dir, key: "r" * 32)
        pid = fork do
          factory = lambda do |path|
            tx = journal.call(path)
            tx.instance_variable_set(:@after_apply, ->(_, n) { Process.kill("KILL", Process.pid) if n == 2 })
            tx
          end
          KnowledgeGraph::Engine.new(vault_root: root, transaction_factory: factory).execute(intent)
          exit! 1
        end
        assert_equal Signal.list.fetch("KILL"), Process.wait2(pid).last.termsig
        assert_raises(KnowledgeSDK::StorageGate::Unavailable) { KnowledgeGraph::GraphReader.new(vault_root: root).find(PERSON_A) }
        graph = KnowledgeGraph::Engine.new(vault_root: root, transaction_factory: journal)
        original = graph.execute(intent)
        refute original.replayed
        assert graph.execute(intent).replayed
        assert_equal "retracted", read_record(root, added.value[:relative_path]).frontmatter["relationship_status"]
        assert_equal "asserted", read_record(root, original.value[:relative_path]).frontmatter["relationship_status"]
        assert_empty Dir.children(dir)
      end
    end
  end

  def test_single_repository_per_relationship_intent
    with_relationship_vault do |_root, engine|
      snapshots = []
      trace = TracePoint.new(:return) do |event|
        if event.defined_class == KnowledgeGraph::RelationshipManager && event.method_id == :repository
          snapshots << event.return_value
        end
      end
      trace.enable do
        added = engine.execute(KnowledgeGraph::AddRelationship.new(source: PERSON_A, predicate: "knows", target: PERSON_B))
        engine.execute(KnowledgeGraph::ReplaceRelationship.new(
          relationship_id: added.entity_ids.first, source: PERSON_A, predicate: "friend_of", target: PERSON_B
        ))
      end
      assert_equal 2, snapshots.size
      refute_same snapshots.first, snapshots.last
      assert_equal PERSON_A, snapshots.first.find_by_path("People/Ada.md").id
      assert_nil snapshots.first.find_by_path("missing.md")
    end
  end

  def test_concurrent_inverse_insert_cannot_create_a_second_symmetric_edge
    with_relationship_vault do |root, engine|
      other = KnowledgeGraph::Engine.new(vault_root: root, run_id: RUN_ID)
      engine.on(:before_commit) do |_context|
        other.execute(KnowledgeGraph::AddRelationship.new(source: PERSON_B, predicate: "knows", target: PERSON_A))
      end
      error = assert_raises(KnowledgeGraph::TransactionError) do
        engine.execute(KnowledgeGraph::AddRelationship.new(source: PERSON_A, predicate: "knows", target: PERSON_B))
      end
      assert_includes error.message, "concurrent modification"
      assert_equal 1, Dir.glob(File.join(root, "Relationships/knows/*.md")).size
    end
  end

  def test_add_normalizes_symmetric_endpoints_and_is_idempotent
    with_relationship_vault do |root, engine|
      intent = KnowledgeGraph::AddRelationship.new(source: PERSON_B, predicate: "knows", target: PERSON_A)

      first = engine.execute(intent)
      second = engine.execute(intent)

      document = read_record(root, first.value.fetch(:relative_path))
      assert_equal PERSON_A, document.frontmatter["subject_id"]
      assert_equal PERSON_B, document.frontmatter["object_id"]
      assert_equal "[[People/Ada|Ada]]", document.frontmatter["subject"]
      refute first.replayed
      assert second.replayed
      assert_equal [RELATIONSHIP_A], second.entity_ids
      assert_equal 1, Dir.glob(File.join(root, "Relationships/knows/*.md")).length
    end
  end

  def test_rejects_invalid_endpoint_types_without_writing
    with_relationship_vault do |root, engine|
      intent = KnowledgeGraph::AddRelationship.new(source: PERSON_A, predicate: "works_for", target: PERSON_B)

      assert_raises(KnowledgeGraph::RelationshipConflict) { engine.execute(intent) }

      assert_empty Dir.glob(File.join(root, "Relationships/works_for/*.md"))
    end
  end

  def test_remove_retracts_and_replace_is_atomic
    with_relationship_vault do |root, engine|
      added = engine.execute(
        KnowledgeGraph::AddRelationship.new(source: PERSON_A, predicate: "knows", target: PERSON_B)
      )
      replaced = engine.execute(
        KnowledgeGraph::ReplaceRelationship.new(
          relationship_id: added.entity_ids.first,
          source: PERSON_A,
          predicate: "friend_of",
          target: PERSON_B,
          attributes: { closeness: "close" }
        )
      )

      old_document = read_record(root, added.value.fetch(:relative_path))
      new_document = read_record(root, replaced.value.fetch(:relative_path))
      assert_equal "retracted", old_document.frontmatter["relationship_status"]
      assert_equal "asserted", new_document.frontmatter["relationship_status"]
      assert_equal "friend_of", new_document.frontmatter["predicate"]
      assert_equal "close", new_document.frontmatter["closeness"]
      assert_equal [RELATIONSHIP_A, RELATIONSHIP_B], replaced.entity_ids

      removed = engine.execute(KnowledgeGraph::RemoveRelationship.new(relationship_id: RELATIONSHIP_B))
      replayed = engine.execute(KnowledgeGraph::RemoveRelationship.new(relationship_id: RELATIONSHIP_B))
      assert_equal "retracted", read_record(root, removed.value.fetch(:relative_path)).frontmatter["relationship_status"]
      assert replayed.replayed
    end
  end

  def test_registry_exposes_inverse_without_creating_duplicate_edge
    with_relationship_vault do |root, engine|
      registry = KnowledgeGraph::RelationshipRegistry.new(vault_root: root)
      assert_equal "employs", registry.inverse_for("works_for")

      engine.execute(KnowledgeGraph::AddRelationship.new(source: PERSON_A, predicate: "knows", target: PERSON_B))
      assert_equal 1, Dir.glob(File.join(root, "Relationships/**/*.md")).length
    end
  end

  private

  def with_relationship_vault
    with_vault do |root|
      copy_system_files(root)
      fixed_time = Time.new(2026, 7, 29, 10, 0, 0, "+03:00")
      engine = KnowledgeGraph::Engine.new(
        vault_root: root,
        run_id: RUN_ID,
        clock: -> { fixed_time },
        id_generator: SequenceIdGenerator.new
      )
      create_person(engine, PERSON_A, "Ada", true)
      create_person(engine, PERSON_B, "Grace", false)
      yield root, engine
    end
  end

  def copy_system_files(root)
    FileUtils.mkdir_p(File.join(root, "_System"))
    FileUtils.mkdir_p(File.join(root, "_System/Schema"))
    FileUtils.cp_r(
      File.join(KnowledgeGraphTestSupport::PERSONAL_CRM_PLUGIN, "schemas"),
      File.join(root, "_System/Schema/Entity Types")
    )
    FileUtils.cp_r(
      File.join(KnowledgeGraphTestSupport::PERSONAL_CRM_PLUGIN, "relationship_types"),
      File.join(root, "_System/Relationship Types")
    )
  end

  def create_person(engine, id, name, is_self)
    attributes = {
      id: id, name: name, tier: "active", sensitivity: "private", data_origin: "public"
    }
    attributes[:is_self] = true if is_self
    engine.execute(KnowledgeGraph::CreateEntity.new(entity_type: "person", attributes: attributes))
  end

  def read_record(root, relative_path)
    KnowledgeGraph::MarkdownDocument.parse(File.read(File.join(root, relative_path)))
  end
end
