# frozen_string_literal: true

require_relative "test_helper"
require "open3"
require "rbconfig"

# Compare the shipped generic validator against an independently materialized
# full tree. All fixtures are local and synthetic, with no external Vault input.
class RC4ValidationParity < Minitest::Test
  Validator = KnowledgeGraph::ExternalValidator
  Context = Struct.new(:transaction)
  GENERIC = KnowledgeSDK.root.join("validators/generic/validate_vault.rb").freeze

  def install(root, files)
    files.each do |path, data|
      file = File.join(root, path)
      FileUtils.mkdir_p(File.dirname(file))
      File.binwrite(file, data)
    end
  end

  def full(files, writes, deletes)
    # RC3 materialized candidate inputs except staged paths, then applied the
    # entire overlay. A directory without any retained children is absent.
    kept = files.reject do |path, _|
      writes.key?(path) || deletes.include?(path) || path.start_with?(".git/", ".obsidian/") ||
        !(path.end_with?(".md", ".icloud") || File.basename(path).downcase.include?("conflicted copy"))
    end
    Dir.mktmpdir do |tree|
      install(tree, kept.merge(writes))
      stdout, stderr, status = Open3.capture3({ "VAULT_ROOT" => tree }, RbConfig.ruby, GENERIC.to_s)
      status.success? ? :ok : [stderr, stdout].reject(&:empty?).join("\n").strip
    end
  end

  def compare(expected, files, writes = {}, deletes = [])
    reference = full(files, writes, deletes)
    assert_equal expected, reference == :ok, files.keys.inspect
    with_vault do |root|
      install(root, files)
      %w[copy auto].each do |strategy|
        tx = KnowledgeGraph::Transaction.new(vault_root: root)
        writes.each { |path, data| tx.write(path, data) }
        deletes.each { |path| tx.delete(path) }
        validator = Validator.new(vault_root: root, validator_path: GENERIC, copy_strategy: strategy)
        actual = begin
          validator.call(Context.new(tx)) ? :ok : :unknown
        rescue KnowledgeGraph::ValidationError => e
          e.message
        end
        assert_equal reference, actual, "#{strategy}: #{files.keys.inspect}"
        files.each { |path, data| assert_equal data.b, File.binread(File.join(root, path)) }
      end
    end
  end

  def test_conflicts_in_source_and_overlay
    %w[Notes/dir.icloud/x.md .hidden/dir/.sync.icloud].each do |name|
      compare(false, { name => "x" })
      compare(true, { name => "x" }, {}, [name])
    end
    compare(false, { "D/CoNfLiCtEd CoPy 2/sub/a.md" => "x" })
    compare(true, { "D/CoNfLiCtEd CoPy 2/sub/a.txt" => "x" })
    compare(false, {}, { "D/dir.icloud/a.txt" => "staged" })
    compare(false, { "D/dir.icloud/a.md" => "", "D/dir.icloud/b.md" => "" }, {}, ["D/dir.icloud/a.md"])
    compare(true, { ".git/file.icloud" => "", ".obsidian/Conflicted Copy.md" => "", "Notes/a.md" => "x" })
    compare(false, { "D/.git/file.icloud" => "" })
  end

  def test_capture_validation_and_overlay
    bad = { "Captures/sub/bad.md" => "broken", "Captures/a.md" => "---\ntype: capture\n---\n" }
    compare(false, bad, { "Notes/elsewhere.md" => "other" })
    compare(false, bad, {}, ["Captures/a.md"])
    compare(true, bad, {}, bad.keys)
    compare(false, {}, bad)
    compare(true, { "Captures-other/a.md" => "x", "nested/Captures/a.md" => "x" })
    Dir.mktmpdir do |dir|
      install(dir, { "captures/a.md" => "x" })
      accepted = Dir.glob("Captures/**/*.md", base: dir).empty?
      compare(accepted, { "captures/a.md" => "x" })
    end
  end

  def test_custom_script_keeps_full_private_tree
    with_vault do |root|
      install(root, { "Notes/plain.md" => "before" })
      Dir.mktmpdir do |scripts|
        path = File.join(scripts, "validate_vault.rb")
        File.write(path, <<~SCRIPT)
          file = File.join(ENV.fetch("VAULT_ROOT"), "Notes/plain.md")
          abort "missing input" unless File.binread(file) == "before"
          abort "shared inode" unless File.stat(file).nlink == 1
          File.binwrite(file, "candidate only")
        SCRIPT
        %w[copy auto].each do |mode|
          validator = Validator.new(vault_root: root, validator_path: path, copy_strategy: mode)
          assert validator.call(Context.new(KnowledgeGraph::Transaction.new(vault_root: root)))
          assert_equal "before", File.binread(File.join(root, "Notes/plain.md"))
        end
      end
    end
  end

  def test_generic_flat_notes_and_full_fallback
    with_vault do |root|
      install(root, { "Notes/Данные.md" => "Тест", "Notes/Λέξη.md" => "Λέξη", "Notes/.hidden.md" => "private" })
      validator = Validator.new(vault_root: root, validator_path: GENERIC)
      original = Open3.method(:capture3)
      {
        ".knowledge/runtime/receipts/example.json" => false, "Captures/bad.md" => false,
        "People/person.md" => true, "Notes/edit.md" => true
      }.each do |staged, should_copy|
        tx = KnowledgeGraph::Transaction.new(vault_root: root)
        tx.write(staged, "overlay")
        check = lambda do |*args|
          candidate = args.first.fetch("VAULT_ROOT")
          assert_equal "overlay", File.binread(File.join(candidate, staged))
          assert_equal should_copy, File.exist?(File.join(candidate, "Notes/Данные.md")), staged
          original.call(*args)
        end
        Open3.stub(:capture3, check) do
          if staged.start_with?("Captures/")
            error = assert_raises(KnowledgeGraph::ValidationError) { validator.call(Context.new(tx)) }
            assert_includes error.message, "Capture requires closed YAML frontmatter"
          else
            assert validator.call(Context.new(tx))
          end
        end
      end
    end
  end

  def test_flat_notes_must_detect_in_place_edits_and_inventory_drift
    %i[edit rename create delete conflict].each do |action|
      with_vault do |root|
        install(root, { "Notes/a.md" => "before", "Notes/b.md" => "unchanged" })
        source = File.join(root, "Notes/a.md")
        tx = KnowledgeGraph::Transaction.new(vault_root: root)
        tx.write(".knowledge/runtime/item.json", "staged")
        Dir.mktmpdir do |dir|
          view = Validator::Candidate.new(root, dir, "auto", generic: true)
          view.prepare(tx)
          refute File.exist?(File.join(dir, "Notes/a.md"))
          view.verify!
          case action
          when :edit
            stamp = File.mtime(source)
            File.write(source, "edited")
            File.utime(stamp, stamp, source)
          when :rename then File.rename(source, source + ".md")
          when :delete then File.unlink(source)
          when :create then File.write(source + ".md", "new")
          when :conflict then File.write(source + ".icloud", "")
          end
          assert_raises(KnowledgeGraph::TransactionError, action.to_s) { view.verify! }
        end
      end
    end
  end

  def test_inventory_drift_across_buffers_and_portable_fallback
    with_vault do |root|
      # More than one 128 KiB native read even with short names.
      install(root, (1..1500).to_h { |i| ["Notes/#{i}.md", "old"] })
      path = File.join(root, "Notes")
      default = Validator::NoteInventory.new(path)
      portable = Class.new(Validator::NoteInventory) do
        private

        def bulk(_directory)
          nil
        end
      end.new(path)
      before = [default.signature, portable.signature]
      assert_equal 1500, before.last.last.size
      assert_equal before, [default.signature, portable.signature]
      name = Dir.children(path).last
      file = File.join(path, name)
      stamp = File.mtime(file)
      File.binwrite(file, "new")
      File.utime(stamp, stamp, file)
      refute_equal before.first, default.signature
      refute_equal before.last, portable.signature
      File.binwrite(File.join(path, "late.icloud"), "")
      assert_nil default.signature
      assert_nil portable.signature
    end
  end

  def test_notes_ambiguity_falls_back_to_complete_candidate
    ["Notes/child/f.md", "Notes/no-extension", "Notes/dir.icloud/x.md",
     "Notes/CONFLICTED COPY.md", "Notes/pending.icloud"].each do |extra|
      with_vault do |root|
        install(root, { "Notes/a.md" => "before", extra => "x" })
        tx = KnowledgeGraph::Transaction.new(vault_root: root)
        tx.write(".knowledge/runtime/item.json", "staged")
        Dir.mktmpdir do |dir|
          view = Validator::Candidate.new(root, dir, "copy", generic: true)
          view.prepare(tx)
          file = File.join(dir, "Notes/a.md")
          assert_equal "before", File.binread(file)
          refute File.identical?(File.join(root, "Notes/a.md"), file)
          view.verify!
        end
      end
    end
    compare(false, { "Notes/Conflicted Copy.md" => "x" }, { ".knowledge/a.json" => "x" })
    compare(false, { "Notes/dir.icloud/x.md" => "x" }, { ".knowledge/a.json" => "x" })
    compare(false, { "Notes/sub/x.md" => "x", "Captures/bad.md" => "bad" }, { ".knowledge/a.json" => "x" })
  end

  def test_unreadable_markdown_outside_captures
    with_vault do |root|
      install(root, { "Notes/private.md" => "x" })
      path = File.join(root, "Notes/private.md")
      File.chmod(0, path)
      begin
        # A privileged test account may still be able to read a mode-000 file.
        next if File.readable?(path)
        validator = Validator.new(vault_root: root, validator_path: GENERIC)
        context = Context.new(KnowledgeGraph::Transaction.new(vault_root: root))
        assert_raises(KnowledgeGraph::ValidationError) { validator.call(context) }
      ensure
        File.chmod(0o600, path)
      end
    end
  end

  def test_symlink_and_late_drift_outside_captures
    with_vault do |root|
      install(root, { "Notes/a.md" => "before" })
      file = File.join(root, "Notes/a.md")
      symlink = File.join(root, "Notes/other.md")
      File.symlink(file, symlink)
      validator = Validator.new(vault_root: root, validator_path: GENERIC)
      context = Context.new(KnowledgeGraph::Transaction.new(vault_root: root))
      assert_raises(KnowledgeGraph::ValidationError) { validator.call(context) }
      File.unlink(symlink)
      stamp = File.mtime(file)
      original = Open3.method(:capture3)
      change = lambda do |*args|
        original.call(*args).tap do
          File.write(file, "edited")
          File.utime(stamp, stamp, file)
        end
      end
      Open3.stub(:capture3, change) do
        assert_raises(KnowledgeGraph::TransactionError) { validator.call(context) }
      end
    end
  end
end
