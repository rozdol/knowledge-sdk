# frozen_string_literal: true

require_relative "test_helper"
require_relative "../validators/personal_crm/parse_cache"

class RC5CrmTest < Minitest::Test
  Context = Struct.new(:transaction)
  SCRIPT = KnowledgeSDK.root.join("validators/personal_crm/validate_vault.rb")
  NOTE = "---\ntags: [normal]\nname: Sentinel\n---\n# Hidden"
  PERSON = <<~MD
    ---
    id: person_01K1D9VB96W7CS7F4M7K8Q2Z0A
    type: person
    schema_version: 1
    name: Synthetic
    aliases: []
    record_status: active
    created_at: 2026-07-29T10:00:00+03:00
    updated_at: 2026-07-29T10:00:00+03:00
    created_by: human
    updated_by: human
    tags: [entity/person]
    tier: active
    sensitivity: private
    data_origin: given_by_subject
    is_self: true
    source_links: ["[[Notes/nested/note]]"]
    ---
  MD

  def validate(validator, root)
    tx = KnowledgeGraph::Transaction.new(vault_root: root)
    yield tx if block_given?
    validator.call(Context.new(tx))
  rescue KnowledgeGraph::ValidationError => e
    e.message
  end

  def test_global_validity_and_reuse
    with_schema_vault do |root|
      FileUtils.mkdir_p(root + "/Notes/nested")
      FileUtils.mkdir_p(root + "/People")
      File.write(root + "/Notes/nested/note.md", NOTE)
      File.write(root + "/People/Test.md", PERSON)
      full, incremental = Array.new(2) do
        KnowledgeGraph::ExternalValidator.new(vault_root: root, validator_path: SCRIPT)
      end
      full.instance_variable_set(:@crm, nil)
      channel = incremental.instance_variable_get(:@crm)
      assert_equal true, validate(incremental, root)
      state = channel.instance_variable_get(:@state)
      assert_equal 32, state.last.bytesize
      refute_includes state.last, "Sentinel"
      [
        ->(tx) { tx.delete("Notes/nested/note.md") },
        ->(tx) { tx.write("Notes/nested/note.md", NOTE.sub("name:", "type:")) },
        ->(tx) { tx.write("Notes/nested/note.md", NOTE.sub("Sentinel", "[broken")) },
        ->(tx) { tx.write("People/Duplicate.md", PERSON) },
        ->(tx) { tx.write("People/Other.md", PERSON.sub("Z0A", "Z0B")) },
        ->(tx) { tx.write("People/Test.md", PERSON.sub("private", "invalid")) },
        ->(tx) { tx.write("Captures/Bad.md", NOTE) },
        ->(tx) { tx.write("Notes/placeholder.icloud", "") },
        ->(tx) { tx.write("_System/Relationship Types/test.md", NOTE) }
      ].each do |change|
        baseline = validate(full, root, &change)
        assert_kind_of String, baseline
        assert_equal baseline, validate(incremental, root, &change)
        assert_same state, channel.instance_variable_get(:@state)
      end
      assert_equal true, validate(incremental, root) { |tx| tx.write("Notes/nested/note.md", NOTE + " edit") }
      assert_equal state, channel.instance_variable_get(:@state)
      channel.stub(:prepare, nil) do
        assert_equal true, validate(incremental, root)
        assert_match(/unknown canonical type/, validate(incremental, root) { |tx| tx.write("Note.md", "---\ntype: missing\n---\n") })
      end
    end
  end

  def test_partial_frames_are_discarded
    with_vault do |root|
      channel = KnowledgeCRMParseCache::Channel.new
      id, file = channel.prepare(root)
      channel.publish(id, file)
      assert_nil channel.instance_variable_get(:@state)
      file.truncate(44)
      file.rewind
      assert_raises(IOError) { KnowledgeCRMParseCache::Worker.new(file) }
    ensure
      file.close! if file
    end
  end

  def test_channel_isolation
    with_vault do |root|
      channel = KnowledgeCRMParseCache::Channel.new
      id, file = channel.prepare(root)
      assert_equal 0, file.stat.nlink
      worker = KnowledgeCRMParseCache::Worker.new(file)
      assert_equal({}, worker.parse("same") { {} })
      assert_nil worker.parse("same") { flunk }
      2.times { assert_equal({"type"=>"person"}, worker.parse("typed") { {"type"=>"person"} }) }
      worker.publish
      channel.publish(id, file)
      with_vault do |other|
        [root, other].each do |path|
          _, other_file = channel.prepare(path)
          begin
            input = KnowledgeCRMParseCache::Worker.new(other_file)
            value = input.parse("same") { {} }
            path == root ? assert_nil(value) : assert_equal({}, value)
          ensure
            other_file.close!
          end
        end
      end
    ensure
      file.close! if file
    end
  end
end
