# frozen_string_literal: true

require_relative "test_helper"

class SemanticIndexTest < Minitest::Test
  Index = KnowledgeSDK::SemanticIndex
  CAPTURE = "capture_01KZAF0000QG5K6E7P8R9S0TG1"

  def setup
    @tmp = Dir.mktmpdir
    @vault = File.join(@tmp, "vault")
    @cache = File.join(@tmp, "cache")
    Dir.mkdir(@cache, 0o700)
    @grants = {}
    @path = note("one", "ремонт автомобиля")
    @index = index
  end

  def teardown
    FileUtils.remove_entry_secure(@tmp)
  end

  def index(**opts)
    Index.new(**{ vault_root: @vault, directory: @cache, model: "axes-v1", policy: "v1",
                  context: "alice", grants: -> { @grants } }.merge(opts))
  end

  def note(id, text, folder: "Notes", sensitivity: "normal", extra: "", lines: [text])
    relative = "#{folder}/#{id}.md"
    path = File.join(@vault, relative)
    FileUtils.mkdir_p(File.dirname(path))
    meta = id == CAPTURE ? "type: capture\nkind: thought\ncreated_by: test\nstatus: inbox\ntitle: Secret\nreview_state: reviewed\ncaptured_at: '2026-01-01T10:00:00Z'" : "type: note"
    File.write(path, "---\nid: #{id}\n#{meta}\nsensitivity: #{sensitivity}\n#{extra}\n---\n#{text}\n")
    @grants[relative] = { id: id, sensitivity: sensitivity, lines: lines }
    path
  end

  def files
    Dir.glob("#{@cache}/*")
  end

  def test_explicit_and_incremental
    assert_empty index(model: nil).search("fix")
    assert_equal :disabled, index(model: nil).sync[:mode]
    assert_empty files
    assert_raises(ArgumentError) { index(model: "https://example.invalid") }
    before = File.binread(@path)
    built = @index.build
    assert_equal 1, built[:embedded]
    assert_equal built.merge(embedded: 0), @index.sync
    note(CAPTURE, "купить билет", folder: "Captures")
    assert_equal 1, @index.sync[:embedded]
    assert_equal [CAPTURE], @index.search("purchase ticket").map { |h| h[:id] }
    assert_equal 1.0, @index.search("fix").first[:score]
    assert_equal before, File.binread(@path)
    files.each do |file|
      refute_includes File.binread(file), "ремонт".b
      refute_includes File.binread(file), "Secret"
    end
    index(model: nil).purge!
    assert_empty @index.search("fix")
    assert_empty files.grep(/vectors/)
  end

  def test_exclusions_before_encoding
    %w[Archive Runtime Evidence Dataset Notes/Archive .hidden].each_with_index { |f, i| note("a#{i}", "secret", folder: f) }
    note("two", "secret", sensitivity: "restricted")
    note("three", "secret", sensitivity: "private")
    note("four", "secret", extra: "status: archived")
    note("five", "%%\nsecret\n%%", lines: ["secret"])
    note("six", "secret\nbook", lines: ["book"])
    note("seven", "secret", extra: "record_status: archived")
    link = note("eight", "secret")
    File.unlink(link)
    File.symlink(@path, link)
    model = @index.instance_variable_get(:@model)
    seen = []
    encode = model.method(:encode)
    model.stub(:encode, ->(s) { seen << s; encode.call(s) }) { @index.build }
    assert_equal ["book", "ремонт автомобиля"].sort, seen.sort
    assert_equal 3, index(allow_private: true).sync[:chunks]
  end

  def test_removal
    @index.sync
    time = File.mtime(@path)
    note("one", "поездка на работу")
    File.utime(time, time, @path)
    assert_empty @index.search("fix")
    assert_equal 1, @index.sync[:embedded]
    note("one", "поездка на работу", sensitivity: "restricted")
    assert_empty @index.search("travel")
    assert_empty files.grep(/vectors/)
    note("one", "dog")
    @index.sync
    @grants.clear
    assert_empty @index.search("dog")
    assert_empty files.grep(/vectors/)
    note("one", "cat")
    @index.sync
    File.unlink(@path)
    assert_empty @index.search("cat")
    assert_empty files.grep(/vectors/)
  end

  def test_isolation_and_gate
    [{ policy: "v2" }, { context: "bob" }, { model: "axes-grams-v1" }, { allow_private: true }].each do |change|
      @index.sync
      assert_empty index(**change).search("fix")
      assert_equal 1, index(**change).sync[:embedded]
    end
    other = File.join(@tmp, "other")
    FileUtils.cp_r(@vault, other)
    assert_empty index(vault_root: other).search("fix")
    marker = KnowledgeSDK::StorageGate.marker(Pathname.new(@vault))
    marker.dirname.mkpath
    marker.write("pending")
    assert_raises(KnowledgeSDK::StorageGate::Unavailable) { @index.search("fix") }
    assert_raises(KnowledgeSDK::StorageGate::Unavailable) { @index.sync }
  end

  def test_revoke_during_encoding
    model = @index.instance_variable_get(:@model)
    encode = model.method(:encode)
    revoke = ->(s) { @grants.clear; encode.call(s) }
    model.stub(:encode, revoke) { assert_equal :stale, @index.sync[:mode] }
    note("one", "dog")
    @index.sync
    model.stub(:encode, revoke) { assert_empty @index.search("dog") }
    assert_empty files.grep(/vectors/)
  end
end
