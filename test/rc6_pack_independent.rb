# frozen_string_literal: true

require_relative "test_helper"
require_relative "../validators/personal_crm/note_pack"

class RC6PackIndependent < Minitest::Test
  Pack = KnowledgeCRMParseCache::NotePack
  Script = KnowledgeSDK.root.join("validators/personal_crm/validate_vault.rb")
  Context = Struct.new(:transaction)
  Path = "Notes/a/one.md"
  Sentinel = "private sentinel not for logs"
  Bad = "---\ntype: synthetic_unknown_type\n---\n"

  def put(root, path, body)
    full = File.join(root, path)
    FileUtils.mkdir_p(File.dirname(full))
    File.binwrite(full, body)
  end

  def check(root, strategy = "copy", full: false, &change)
    validator = KnowledgeGraph::ExternalValidator.new(vault_root: root, validator_path: Script,
                                                      copy_strategy: strategy)
    validator.instance_variable_set(:@crm, nil) if full
    transaction = KnowledgeGraph::Transaction.new(vault_root: root)
    transaction.write(".knowledge/runtime/synthetic.json", "{}")
    change.call(transaction) if change
    validator.call(Context.new(transaction))
  rescue KnowledgeGraph::ValidationError => e
    refute_includes e.message, Sentinel
    false
  end

  def test_conflict_ancestors_and_ordinary_pack_are_independent
    ["sync.icloud", "a/folder conflicted copy/b", "dir.icloud/sub", "dir[0]/sub"].each do |ancestor|
      with_vault do |root|
        put(root, Path, Sentinel)
        unsafe = "Notes/#{ancestor}/other.md"
        put(root, unsafe, "ok")
        baseline = check(root, full: true)
        assert_equal ancestor.include?("["), baseline
        original = Open3.method(:capture3)
        probe = lambda do |*args|
          assert_includes args, "--notes"
          candidate = args.first.fetch("VAULT_ROOT")
          refute File.exist?(File.join(candidate, Path))
          assert File.file?(File.join(candidate, unsafe))
          original.call(*args)
        end
        %w[auto copy].each do |mode|
          assert_equal baseline, Open3.stub(:capture3, probe) { check(root, mode) }
        end
      end
    end
  end

  def test_overlay_and_aliases
    with_vault do |root|
      put(root, Path, Bad)
      put(root, "Notes/b.md", Sentinel)
      edits = [
        [false, ->(tx) { tx.write("Notes/b.md", "ok") }],
        [true, ->(tx) { tx.write(Path, "ok") }],
        [false, ->(tx) { tx.write(Path, "---\nx: [\n---\n") }],
        [true, ->(tx) { tx.delete(Path) }],
        [false, ->(tx) { tx.move(Path, "Notes/new.md") }],
        [false, ->(tx) { tx.delete(Path); tx.write("Notes/new.md", Bad) }]
      ]
      edits.each do |expected, edit|
        assert_equal expected, check(root, full: true, &edit)
        assert_equal expected, check(root, &edit)
        assert_equal Bad, File.binread(File.join(root, Path))
      end
      original = Open3.method(:capture3)
      probe = lambda do |*args|
        refute_includes args, "--notes"
        original.call(*args)
      end
      edit = ->(tx) { tx.write("Notes/a/ONE.md", "ok") }
      baseline = check(root, full: true, &edit)
      assert_equal baseline, Open3.stub(:capture3, probe) { check(root, &edit) }
    end
  end

  def test_encoding_parity
    with_vault do |root|
      ["", "αβγ", "foo\xff".b, "---\nkey: \xff\n---\n".b, "---\nkey: ok\n---\n\xff".b,
       "---\r\ntype: missing\r\n---\r\n", "\uFEFF---\ntype: missing\n---\n"].each do |bytes|
        put(root, Path, bytes)
        assert_equal check(root, full: true), check(root)
      end
    end
  end

  def test_descriptor_absent_or_corrupted_refuses_before_success
    with_vault do |root|
      put(root, Path, Sentinel)
      original = Open3.method(:capture3)
      %i[closed truncated damaged].each do |kind|
        passed = nil
        probe = lambda do |*args|
          assert_includes args, "--notes"
          options = args.last
          passed = options.fetch(Pack::FD)
          assert_equal 0, passed.stat.nlink
          assert_equal 0, passed.stat.mode & 0077
          refute_includes args.inspect, Sentinel
          refute File.exist?(File.join(args.first.fetch("VAULT_ROOT"), Path))
          case kind
          when :closed then options[Pack::FD] = :close
          when :truncated then passed.truncate(1)
          when :damaged
            passed.write("x")
            passed.rewind
          end
          original.call(*args)
        end
        refute Open3.stub(:capture3, probe) { check(root) }
        assert passed.closed?
        assert check(root)
      end
    end
  end

  def test_valid_digest_cannot_admit_bad_frame
    frame = ->(path) { [path.bytesize, 0].pack("NN") + path.b }
    [frame.call(Path) * 2, frame.call("Notes/../x.md"), frame.call("Notes/x\xff.md".b),
     frame.call("Captures/synthetic.md"), frame.call(Path) + "trailing"].each do |data|
      Tempfile.create("rc6-test") do |io|
        File.unlink(io.path)
        io.binmode
        io.write(data + Digest::SHA256.digest(data))
        io.rewind
        assert_raises(IOError) { Pack.unpack(io) }
      end
    end
  end
end
