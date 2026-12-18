# frozen_string_literal: true

require_relative "test_helper"

class RC6Independent < Minitest::Test
  Index = KnowledgeSDK::SemanticIndex
  Snapshot = Index::GrantSnapshot

  def setup
    @home = Dir.mktmpdir
    @root = File.join(@home, "vault")
    @cache = File.join(@home, "cache")
    Dir.mkdir(@cache, 0700)
    @previous = KnowledgeSDK.config_path
    KnowledgeSDK.config_path = File.join(@home, "config.yml")
    @input = {}
    @path = note("public", "northern garden")
    @current = Snapshot.new(@input)
  end

  def teardown
    KnowledgeSDK.config_path = @previous
    FileUtils.remove_entry_secure(@home)
  end

  def note(id, text, sensitivity = "normal", folder = "Notes")
    relative = "#{folder}/#{id}.md"
    file = File.join(@root, relative)
    FileUtils.mkdir_p(File.dirname(file))
    File.binwrite(file, "---\nid: #{id}\ntype: note\nsensitivity: #{sensitivity}\n---\n#{text}\n")
    @input[relative] = { id: id.dup, sensitivity: sensitivity.dup, lines: text.split("\n") }
    file
  end

  def reader(**options)
    Index.new(**{ vault_root: @root, directory: @cache, model: "axes-grams-v1",
      policy: "test", context: "a", grants: -> { @current } }.merge(options))
  end

  def test_snapshot_owns_deep_immutable_values
    raw = @input.fetch("Notes/public.md")
    raw[:id].replace("mutated")
    raw[:sensitivity].replace("restricted")
    raw[:lines][0].replace("changed")
    raw[:lines] << "extra"
    @input.clear
    entry = @current.fetch("Notes/public.md")
    assert_equal({ id: "public", sensitivity: "normal", lines: ["northern garden"] }, entry)
    [@current, entry, entry[:id], entry[:sensitivity], entry[:lines], entry[:lines][0],
     @current.tickets(false), @current.tickets(false).keys.first, @current.tickets(false).values.first].each do |obj|
      assert obj.frozen?, obj.class.to_s
    end
    index = reader
    assert_equal 1, index.sync[:chunks]
    assert_equal ["public"], index.search("garden").map { |h| h[:id] }
    # Replacing the returned snapshot is the actual authorization change.
    @current = Snapshot.new({})
    assert_empty index.search("garden")
    assert_empty index.retrieve("garden", mode: :hybrid)[:hits]
    assert_empty Dir.children(@cache).grep(/vectors/)
  end

  def test_frozen_hash_with_mutable_line_requires_a_deep_copy
    line = +"northern garden"
    raw = { id: "public", sensitivity: "normal", lines: [line].freeze }.freeze
    @current = Snapshot.new({ "Notes/public.md" => raw })
    line.replace("hidden")
    assert_equal ["northern garden"], @current.fetch("Notes/public.md")[:lines]
    intact = { id: "public", sensitivity: "normal", lines: ["northern garden"].freeze }.freeze
    snapshot = Snapshot.new({ "Notes/public.md" => intact })
    assert_equal snapshot.tickets(false), @current.tickets(false)
    @current = snapshot
    index = reader
    assert_equal 1, index.sync[:chunks]
    assert_equal ["public"], index.retrieve("garden", mode: :hybrid)[:hits].map { |h| h[:id] }
    @current = Snapshot.new({})
    assert_empty index.retrieve("garden", mode: :hybrid)[:hits]
  end

  def test_hash_and_snapshot_ranking_and_scope
    note("private", "northern garden secret", "private")
    note("restricted", "northern garden hidden", "restricted")
    note("archived", "northern garden archive", "normal", "Archive")
    note("deep", "northern garden inner", "normal", "Notes/sub")
    note("foreign", "northern garden stranger", "normal", "Evidence")
    note("visible", "northern garden text\nrestricted line")
    @input["Notes/visible.md"][:lines].pop
    @current = Snapshot.new(@input)
    [true, false].each do |permit|
      index = reader(allow_private: permit)
      baseline = reader(allow_private: permit, grants: -> { @input })
      expected = permit ? %w[private public visible] : %w[public visible]
      assert_equal expected.size, index.sync[:chunks]
      %i[lexical hybrid].each do |mode|
        result = index.retrieve("northern garden", mode: mode)
        assert_equal mode, result[:mode]
        assert_equal expected, result[:hits].map { |hit| hit[:id] }.sort
        assert_equal baseline.retrieve("northern garden", mode: mode), result
      end
      assert_empty index.retrieve("restricted line")[:hits]
      assert_equal baseline.search("garden"), index.search("garden")
    end
    other = File.join(@home, "other")
    FileUtils.cp_r(@root, other)
    [{ context: "b" }, { policy: "other" }, { vault_root: other }, { allow_private: true }].each do |override|
      reader.sync
      assert_empty reader(**override).search("garden")
    end
  end

  def test_revocation_during_encoding_and_final_check
    index = reader
    index.sync
    model = index.instance_variable_get(:@model)
    encode = model.method(:encode)
    model.stub(:encode, ->(text) { @current = Snapshot.new({}); encode.call(text) }) do
      assert_empty index.retrieve("garden", mode: :hybrid)[:hits]
    end
    assert_empty Dir.children(@cache).grep(/vectors/)
    @current = Snapshot.new(@input)
    index.sync
    # Change the callback immediately after ranking, before final source verification.
    combine = Index::Ranking.method(:combine)
    Index::Ranking.stub(:combine, lambda { |*args|
      result = combine.call(*args)
      @current = Snapshot.new({})
      result
    }) do
      assert_empty index.retrieve("garden", mode: :hybrid)[:hits]
    end
    assert_empty Dir.children(@cache).grep(/vectors/)
  end

  def test_source_can_revoke_despite_unchanged_snapshot
    index = reader
    index.sync
    stat = File.stat(@path)
    File.binwrite(@path, File.binread(@path).sub("northern", "southern"))
    File.utime(stat.atime, stat.mtime, @path)
    assert_empty index.retrieve("northern", mode: :hybrid)[:hits]
    note("public", "northern garden")
    index.sync
    note("public", "northern garden", "restricted")
    assert_empty index.search("garden")
    note("public", "northern garden")
    index.sync
    File.unlink(@path)
    assert_empty index.retrieve("garden", mode: :hybrid)[:hits]
    assert_empty Dir.children(@cache).grep(/vectors/)
  end

  def test_revoked_during_publish_and_pending_gate
    index = reader
    model = index.instance_variable_get(:@model)
    encode = model.method(:encode)
    model.stub(:encode, ->(text) { @current = Snapshot.new({}); encode.call(text) }) do
      assert_equal :stale, index.sync[:mode]
    end
    assert_empty Dir.children(@cache).grep(/vectors/)
    @current = Snapshot.new(@input)
    index.sync
    marker = KnowledgeSDK::StorageGate.marker(Pathname.new(@root))
    marker.dirname.mkpath
    marker.write("pending")
    assert_raises(KnowledgeSDK::StorageGate::Unavailable) { index.retrieve("garden", mode: :hybrid) }
    assert_raises(KnowledgeSDK::StorageGate::Unavailable) { index.sync }
  end
end
