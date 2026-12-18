# frozen_string_literal: true

require_relative "test_helper"

class ExternalValidatorTest < Minitest::Test
  Validator = KnowledgeGraph::ExternalValidator
  Candidate = Validator::Candidate
  Context = Struct.new(:transaction)
  TEXT = "---\r\ncustom: α\r\n---\r\n# Человек\r\n\r\nA  B\r\n".freeze

  def fixture
    with_vault do |root|
      @root = Pathname.new(root)
      @file = @root.join("human.md")
      @file.binwrite(TEXT)
      @tx = KnowledgeGraph::Transaction.new(vault_root: @root)
      Dir.mktmpdir { |dir| yield Pathname.new(dir) }
    end
  end

  def test_custom_script_and_loader_keep_normal_startup
    fixture do |dir|
      custom = Validator.new(vault_root: @root, validator_path: dir.join("validate_vault.rb"))
      assert_equal [], custom.send(:startup_flags)
      saved = ENV["RUBYOPT"]
      begin
        ENV["RUBYOPT"] = "-w"
        builtin = Validator.new(vault_root: @root, validator_path: KnowledgeSDK.validator_path(@root))
        assert_equal [], builtin.send(:startup_flags)
      ensure
        ENV["RUBYOPT"] = saved
      end
    end
  end

  def test_overlay_is_complete_and_isolated
    %w[auto copy].each do |mode|
      fixture do |dir|
        @root.join("other.md").write("old")
        @root.join("delete.md").write("remove")
        @root.join(".hidden").mkpath
        @root.join(".hidden/x.icloud").write("x")
        @root.join("file (CONFLICTED COPY).txt").write("collision")
        @root.join(".git").mkpath
        @root.join(".git/private.md").write("no")
        @root.join("secret.bin").write("no")
        @tx.write("other.md", "replacement").delete("delete.md").write("nested/new.md", "staged")
        surface = Candidate.new(@root, dir.to_s, mode)
        surface.prepare(@tx)
        assert_equal TEXT.b, dir.join("human.md").binread
        assert_equal "replacement", dir.join("other.md").read
        assert_equal "staged", dir.join("nested/new.md").read
        assert dir.join(".hidden/x.icloud").file?
        assert dir.join("file (CONFLICTED COPY).txt").file?
        refute dir.join("delete.md").exist?
        refute dir.join(".git").exist?
        refute dir.join("secret.bin").exist?
        assert_equal 1, dir.join("human.md").stat.nlink
        refute File.identical?(@file, dir.join("human.md"))
        dir.join("human.md").binwrite("candidate only")
        assert_equal TEXT.b, @file.binread
        assert_equal "old", @root.join("other.md").read
        assert_equal "remove", @root.join("delete.md").read
        surface.verify!
        @file.binwrite("external change")
        assert_equal "candidate only", dir.join("human.md").read
        assert_raises(KnowledgeGraph::TransactionError) { surface.verify! }
      end
    end
  end

  def test_clone_failure_uses_independent_copy
    fixture do |dir|
      surface = Candidate.new(@root, dir.to_s, "auto")
      called = false
      surface.instance_variable_set(:@clone, ->(*) { called = true; -1 })
      surface.prepare(@tx)
      assert called
      assert_equal TEXT.b, dir.join("human.md").binread
      refute File.identical?(@file, dir.join("human.md"))
    end
  end

  def test_symlinks_and_partial_destinations_fail_closed
    fixture do |dir|
      @root.join("alias.md").make_symlink(@file)
      assert_raises(KnowledgeGraph::ValidationError) { Candidate.new(@root, dir.to_s, "auto").prepare(@tx) }
      @root.join("alias.md").unlink
      dir.join("human.md").make_symlink(@file)
      assert_raises(Errno::EEXIST) { Candidate.new(@root, dir.to_s, "copy").prepare(@tx) }
      assert_equal TEXT.b, @file.binread
    end
  end

  def test_external_change_during_validator_prevents_commit
    fixture do |_dir|
      validator = Validator.new(vault_root: @root, validator_path: KnowledgeSDK.validator_path(@root))
      hook = lambda do |*args|
        assert_equal "candidate", File.read(File.join(args.first.fetch("VAULT_ROOT"), "human.md"))
        @root.join("conflicted copy.txt").write("new file")
        ["", "", Struct.new(:success?).new(true)]
      end
      @tx.write("human.md", "candidate")
      Open3.stub(:capture3, hook) do
        assert_raises(KnowledgeGraph::TransactionError) { validator.call(Context.new(@tx)) }
      end
      assert_equal TEXT.b, @file.binread
    end
  end

  def test_disk_failure_and_nested_temporary_root
    fixture do |_dir|
      Dir.mktmpdir("nested", @root.to_s) do |inside|
        assert_raises(KnowledgeGraph::ValidationError) { Candidate.new(@root, inside, "copy") }
      end
      validator = Validator.new(vault_root: @root, validator_path: KnowledgeSDK.validator_path(@root),
                                copy_strategy: "copy")
      @root.join("large.md").binwrite("a" * 65_537)
      IO.stub(:copy_stream, ->(*) { raise Errno::ENOSPC, @file.to_s }) do
        error = assert_raises(KnowledgeGraph::ValidationError) { validator.call(Context.new(@tx)) }
        refute_includes error.message, @file.to_s
        assert_nil error.cause
      end
      assert_equal TEXT.b, @file.binread
    end
  end

  def test_validator_failure_and_cleanup
    fixture do |_dir|
      @tx.write("nested/missing.icloud", "pending")
      validator = Validator.new(vault_root: @root, validator_path: KnowledgeSDK.validator_path(@root))
      parent = nil
      original = Open3.method(:capture3)
      Open3.stub(:capture3, lambda { |*args|
        parent = args.first.fetch("VAULT_ROOT")
        original.call(*args)
      }) do
        assert_raises(KnowledgeGraph::ValidationError) { validator.call(Context.new(@tx)) }
      end
      refute File.exist?(parent)
      assert_equal TEXT.b, @file.binread
    end
  end
end
