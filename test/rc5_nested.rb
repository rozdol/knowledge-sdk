# frozen_string_literal: true

require_relative "test_helper"

class RC5Nested < Minitest::Test
  Validator = KnowledgeGraph::ExternalValidator

  def test_projection_is_per_leaf_and_checks_every_ancestor
    %w[auto copy].product(%w[rename edit create delete conflict]).each do |mode, change|
      with_vault do |root|
        leaf = "Notes/Δ/проект"
        path = "#{leaf}/a.md"
        FileUtils.mkdir_p(File.join(root, leaf))
        FileUtils.mkdir_p(File.join(root, "Notes/other"))
        source = File.join(root, path)
        File.write(source, "abc")
        File.write(File.join(root, "Notes/other/x.md"), "plain")
        File.write(File.join(root, "Notes/other/z.txt"), "ambiguous")
        tx = KnowledgeGraph::Transaction.new(vault_root: root)
        tx.write(".knowledge/item.json", "{}")
        Dir.mktmpdir do |dir|
          view = Validator::Candidate.new(root, dir, mode, generic: true)
          view.prepare(tx)
          refute File.exist?(File.join(dir, path))
          assert_equal "plain", File.read(File.join(dir, "Notes/other/x.md"))
          view.verify!
          case change
          when "rename" then File.rename(File.dirname(source), File.dirname(source) + ".icloud")
          when "edit"
            time = File.mtime(source)
            File.write(source, "def")
            File.utime(time, time, source)
          when "create" then File.write(source + ".md", "extra")
          when "delete" then File.unlink(source)
          when "conflict" then File.write(source + ".icloud", "")
          end
          assert_raises(KnowledgeGraph::TransactionError) { view.verify! }
        end
      end
    end
  end

  def test_conflict_above_leaf_cannot_disappear
    ["a.icloud", "b CONFLICTED COPY", "safe/dir.icloud"].each do |ancestor|
      with_vault do |root|
        parent = File.join(root, "Notes", ancestor, "leaf")
        FileUtils.mkdir_p(parent)
        File.write(File.join(parent, "x.md"), "abc")
        tx = KnowledgeGraph::Transaction.new(vault_root: root)
        tx.write(".knowledge/item.json", "{}")
        validator = Validator.new(vault_root: root,
          validator_path: KnowledgeSDK.root.join("validators/generic/validate_vault.rb"))
        assert_raises(KnowledgeGraph::ValidationError) { validator.call(Struct.new(:transaction).new(tx)) }
      end
    end
  end
end
