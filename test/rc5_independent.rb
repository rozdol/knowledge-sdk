# frozen_string_literal: true

require_relative "test_helper"

class RC5IndependentTest < Minitest::Test
  Context = Struct.new(:transaction)
  Validator = KnowledgeGraph::ExternalValidator

  def stage(root)
    tx = KnowledgeGraph::Transaction.new(vault_root: root)
    tx.write(".knowledge/runtime/probe.json", "{}")
    Context.new(tx)
  end

  def validator(root, profile, copy)
    Validator.new(vault_root: root, validator_path: KnowledgeSDK.root.join("validators", profile, "validate_vault.rb"),
                  copy_strategy: copy)
  end

  def put(root, path, body)
    full = File.join(root, path)
    FileUtils.mkdir_p(File.dirname(full))
    File.binwrite(full, body)
    full
  end

  def test_conflict_ancestor_with_only_projectable_children
    %w[auto copy].product(["hidden.icloud", ".CoNfLiCtEd CoPy", "a[1]/b/c.icloud"]).each do |copy, ancestor|
      with_vault do |root|
        put(root, "Notes/sibling/ok.md", "ok")
        put(root, "Notes/#{ancestor}/nested/only.md", "ok")
        assert_raises(KnowledgeGraph::ValidationError) { validator(root, "generic", copy).call(stage(root)) }
      end
    end
  end

  def test_same_basename_in_separate_leaves_and_drift
    %w[auto copy].product(%w[one two]).each do |copy, leaf|
      with_vault do |root|
        files = %w[one two].map { |part| put(root, "Notes/#{part}/shared/x.md", "before") }
        Dir.mktmpdir do |tmp|
          candidate = Validator::Candidate.new(root, tmp, copy, generic: true)
          candidate.prepare(stage(root).transaction)
          files.each { |f| refute File.exist?(f.sub(root, tmp)) }
          file = File.join(root, "Notes", leaf, "shared/x.md")
          old = File.stat(file)
          File.binwrite(file, "edited")
          File.utime(old.atime, old.mtime, file)
          assert_raises(KnowledgeGraph::TransactionError) { candidate.verify! }
        end
      end
    end
  end

  def test_crm_global_constraints_and_cold_warm_equivalence
    with_schema_vault do |root|
      person = <<~MD
        ---
        type: person
        id: person_00000000000000000000000001
        schema_version: 1
        record_status: active
        created_at: 2026-01-01
        updated_at: 2026-01-01
        created_by: human
        updated_by: human
        tags: [entity/person]
        tier: active
        sensitivity: normal
        data_origin: public
        name: Example
        aliases: []
        is_self: true
        source_links: ["[[Notes/deep/source]]"]
        ---
        synthetic
      MD
      put(root, "People/one.md", person)
      file = put(root, "Notes/deep/source.md", "plain")
      %w[auto copy].each do |copy|
        check = validator(root, "personal_crm", copy)
        2.times { assert check.call(stage(root)) }
        [
          ["People/two.md", person.sub("is_self: true", "is_self: false"), "duplicate ID"],
          ["People/two.md", person.sub("0001\n", "0002\n"), "More than one active Person"],
          ["Notes/deep/source.md", nil, "broken wiki link"],
          ["_System/Schema/Entity Types/repeated.md", "---\nschema_key: person\n---\n", "duplicate schema_key"]
        ].each do |relative, data, error|
          context = stage(root)
          data ? context.transaction.write(relative, data) : context.transaction.delete(relative)
          rejected = assert_raises(KnowledgeGraph::ValidationError) { check.call(context) }
          assert_includes rejected.message, error
          assert check.call(stage(root))
        end
        old = File.stat(file)
        File.binwrite(file, "---\nx")
        File.utime(old.atime, old.mtime, file)
        rejected = assert_raises(KnowledgeGraph::ValidationError) { check.call(stage(root)) }
        assert_includes rejected.message, "unclosed frontmatter"
        File.binwrite(file, "plain")
        assert check.call(stage(root))
      end
    end
  end

  def test_crm_cached_untyped_yaml_cannot_suppress_new_canonical_type
    with_vault do |root|
      body = "---\nkind: synthetic_probe\n---\nbody"
      file = put(root, "Notes/sub/x.md", body)
      validator = validator(root, "personal_crm", "copy")
      2.times { assert validator.call(stage(root)) }
      channel = validator.instance_variable_get(:@crm)
      state = channel.instance_variable_get(:@state)
      assert_equal 32, state.last.bytesize
      refute_includes state.last, "synthetic_probe"
      old = File.stat(file)
      File.binwrite(file, body.sub("kind", "type"))
      File.utime(old.atime, old.mtime, file)
      assert_equal old.size, File.size(file)
      error = assert_raises(KnowledgeGraph::ValidationError) { validator.call(stage(root)) }
      assert_includes error.message, "unknown canonical type"
      assert_same state, channel.instance_variable_get(:@state)
      File.binwrite(file, body)
      assert validator.call(stage(root))
    end
  end

  def test_recovery_verifies_all_nested_bytes_and_manifest
    with_vault do |home|
      previous = KnowledgeSDK.config_path
      KnowledgeSDK.config_path = File.join(home, "config.yml")
      root = File.join(home, "source")
      file = put(root, "Notes/a/b/x.md", "before")
      db = File.join(home, "external.sqlite3")
      StructuredDataset::Engine.new(vault_root: root, database_path: db)
      pilot = KnowledgeSDK::Storage::Pilot.new(vault_root: root, database_path: db)
      backup = File.join(home, "copy")
      expected = pilot.preflight.fetch("plan_sha256")
      digest = pilot.snapshot(backup, expected: expected, writers_stopped: true).fetch("manifest_sha256")
      check = -> { pilot.verify(backup, expected: digest).fetch("status") }
      saved = File.join(backup, "vault/Notes/a/b/x.md")
      refute File.identical?(saved, file)
      assert_equal "ok", check.call
      File.binwrite(saved, "edited")
      assert_raises(KnowledgeSDK::Error) { check.call }
      File.unlink(saved)
      File.symlink(file, saved)
      assert_raises(KnowledgeSDK::Error) { check.call }
      File.unlink(saved)
      File.binwrite(saved, "before")
      assert_equal "ok", check.call
      File.open(File.join(backup, "manifest.json"), "ab") { |f| f << " " }
      assert_raises(KnowledgeSDK::Error) { check.call }
      assert_equal "before", File.binread(file)
    ensure
      KnowledgeSDK.config_path = previous
    end
  end
end
