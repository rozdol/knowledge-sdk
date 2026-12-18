# frozen_string_literal: true

require_relative "semantic_index_test"

class SemanticIndexTest
  def test_orphaned_generation_never_reports_purged
    @index.build
    key = files.grep(/key$/).fetch(0)
    original = File.binread(key)
    File.unlink(key)
    assert_raises(Index::Unsafe) { @index.purge! }
    assert_raises(Index::Unsafe) { @index.sync }
    File.open(key, "wb", 0o600) { |io| io.write("z" * 32) }
    assert_raises(Index::Unsafe) { @index.purge! }
    File.binwrite(key, original)
    @index.purge!
    assert_empty files.grep(/vectors/)
  end

  def test_crash_matrix
    %i[populated staged published].product(%i[add revoke]).each do |phase, action|
      @index.purge!
      note("one", "dog")
      @grants.delete("Notes/two.md")
      @index.sync
      old = files.grep(/vectors$/).first
      note("two", "book")
      File.unlink(@path) if action == :revoke
      pid = fork do
        store = @index.instance_variable_get(:@store)
        store.define_singleton_method(:checkpoint) do |point|
          Process.kill("KILL", Process.pid) if phase == point
        end
        @index.sync
        exit! 1
      end
      assert_equal Signal.list.fetch("KILL"), Process.wait2(pid).last.termsig
      assert_equal(action == :add || phase == :published, File.exist?(old))
      assert_equal(phase == :published ? ["two"] : [], index.search("book").map { |h| h[:id] })
      assert_equal(action == :add ? ["one"] : [], index.search("dog").map { |h| h[:id] })
      assert_empty files.grep(/partial/)
      assert_equal(action == :add ? 2 : 1, index.sync[:chunks])
      assert_equal ["two"], index.search("book").map { |h| h[:id] }
    end
  end

  def test_pressure_corruption_and_links
    @index.build
    live = files.grep(/vectors$/).first
    note("two", "book")
    store = @index.instance_variable_get(:@store)
    store.stub(:checkpoint, ->(_) { raise Errno::ENOSPC }) do
      assert_raises(Errno::ENOSPC) { @index.sync }
      assert_equal ["one"], @index.search("fix").map { |h| h[:id] }
      File.unlink(@path)
      assert_raises(Errno::ENOSPC) { @index.sync }
      assert_empty files.grep(/vectors/)
    end
    @index.sync
    File.open(live, "ab") { |f| f.write("x") }
    assert_empty @index.search("book")
    assert_equal 1, @index.sync[:embedded]
    foreign = File.join(@cache, "foreign")
    File.write(foreign, "keep")
    File.chmod(0o600, foreign)
    File.symlink(foreign, live + ".partial")
    assert_raises(Index::Unsafe) { @index.sync }
    File.unlink(live + ".partial")
    File.link(live, live + ".copy")
    assert_raises(Index::Unsafe) { @index.purge! }
    File.unlink(live + ".copy")
    @index.purge!
    assert_equal "keep", File.read(foreign)
  end

  def test_readers_and_removal
    note("two", "book")
    @index.sync
    File.unlink(@path)
    threads = 4.times.map do
      Thread.new { 5.times.map { index.search("book fix").map { |h| h[:id] } } }
    end
    threads.each { |t| assert_equal [["two"]] * 5, t.value }
    assert_equal 0, @index.sync[:embedded]
    files.each { |path| refute_includes File.binread(path), '"one"' }
  end

  def test_local_table
    weights = { "ремонт" => [3, 4], "fix" => [1, 0] }
    table = index(model: "mean-v1", weights: weights)
    table.sync
    assert_in_delta 0.6, table.search("fix").first[:score], 1e-10
    assert_empty table.search("unknown")
    weights["fix"] = [0, 1]
    assert_empty index(model: "mean-v1", weights: weights).search("fix")
    assert_raises(ArgumentError) { index(model: "mean-v1", weights: { "x" => [Float::NAN] }) }
    assert_raises(ArgumentError) { index(model: "mean-v1", weights: { "x" => [1], "y" => [1, 2] }) }
  end

  def test_identity_and_hidden_edits
    initial = @index.sync
    assert_empty index(context: "other").search("fix")
    note("one", "ремонт автомобиля", extra: "title: hidden")
    assert_equal initial.merge(embedded: 0), @index.sync
    note("one", "ремонт автомобиля", extra: "sensitivity: restricted\nsensitivity: normal")
    assert_empty @index.search("fix")
    assert_empty files.grep(/vectors/)
    File.rename(@cache, @cache + "-orig")
    File.symlink(@vault, @cache)
    assert_raises(Index::Unsafe) { @index.sync }
    assert_equal ["Notes"], Dir.children(@vault)
  end

  def test_capture_deletion_and_acl_change
    path = note(CAPTURE, "book", folder: "Captures")
    @index.sync
    assert_equal [CAPTURE], @index.search("книга").map { |h| h[:id] }
    File.write(path, File.read(path).sub("status: inbox", "status: archived"))
    assert_empty @index.search("book")
    files.each { |file| refute_includes File.binread(file), CAPTURE }
    note(CAPTURE, "book", folder: "Captures", sensitivity: "private")
    private_index = index(allow_private: true)
    assert_equal 2, private_index.sync[:chunks]
    assert_empty @index.search("book")
    assert_empty files.grep(/vectors/)
  end

  def test_late_revocation_and_equal_length_external_edit
    note("one", "dog")
    @index.build
    timestamp = File.mtime(@path)
    before = File.size(@path)
    File.write(@path, File.read(@path).sub("dog", "cat"))
    File.utime(timestamp, timestamp, @path)
    assert_equal before, File.size(@path)
    assert_empty @index.search("dog")
    assert_empty files.grep(/vectors/)

    note("one", "dog")
    @index.build
    note("two", "book")
    store = @index.instance_variable_get(:@store)
    store.stub(:checkpoint, ->(phase) { File.unlink(@path) if phase == :staged }) do
      assert_equal :stale, @index.sync[:mode]
    end
    assert_empty files.grep(/vectors/)
    assert_empty @index.search("dog")
    assert_equal 1, @index.sync[:embedded]
  end

  def test_no_network_and_stable_hidden_body
    require "socket"
    note("one", "book\nsecret", lines: ["book"])
    deny = ->(*) { raise "network attempt" }
    TCPSocket.stub(:new, deny) do
      Socket.stub(:tcp, deny) do
        initial = @index.sync
        hits = @index.search("книга")
        note("one", "book\ncat", lines: ["book"])
        assert_equal initial.merge(embedded: 0), @index.sync
        assert_equal hits, @index.search("книга")
        assert_empty @index.search("cat")
      end
    end
  end

  def test_missing_model_and_adversarial_source
    reader = Index.for_search(vault_root: @vault, directory: @cache, model: "mean-v1",
                              context: "alice", policy: "v1", grants: -> { @grants })
    result = reader.retrieve("ремонт", mode: :hybrid)
    assert_equal :lexical, result[:mode]
    assert_equal :unavailable, result[:fallback]
    assert_equal "one", result[:hits].first[:id]
    assert_empty files
    @index.build
    dir = File.dirname(@path)
    File.rename(dir, dir + "-old")
    File.symlink(dir + "-old", dir)
    assert_empty @index.retrieve("ремонт", mode: :hybrid)[:hits]
    assert_empty files.grep(/vectors/)
  end

  def test_concurrent_hybrid_while_publishing
    @index.build
    threads = 4.times.map do
      Thread.new { 5.times.map { index.retrieve("ремонт", mode: :hybrid)[:hits].map { |h| h[:id] } } }
    end
    3.times { @index.purge!; @index.build }
    threads.each { |thread| assert_equal [["one"]] * 5, thread.value }
  end
end

class SemanticIndexTest
  def test_same_size_grant_replacement_falls_back
    @index.build
    @grants.clear
    note("other", "book")
    result = @index.retrieve("book", mode: :hybrid)
    assert_equal :lexical, result[:mode]
    assert_equal ["other"], result[:hits].map { |hit| hit[:id] }
    assert_empty files.grep(/vectors/)
  end

  def test_database_checksum_and_sidecars
    @index.build
    db = files.grep(/sqlite3$/).fetch(0)
    [db, db.sub(".0.sqlite3", ".1.sqlite3")].each do |slot|
      File.open(slot + "-wal", "wb", 0o600) { |io| io.write("unknown") }
      assert_raises(Index::Unsafe) { @index.search("fix") }
      assert_equal :lexical, @index.retrieve("ремонт", mode: :hybrid)[:mode]
      File.unlink(slot + "-wal")
    end
    File.open(db, "r+b") { |io| io.write("broken") }
    assert_empty @index.search("fix")
    assert_empty files.grep(/vectors/)
    assert_equal 1, @index.sync[:embedded]
  end

  def test_frontier_revocation_and_bounded_reads
    512.times { |i| note("item#{i}", "dog") }
    winner = note("winner", "book")
    @index.sync
    projection = @index.instance_variable_get(:@projection)
    read = projection.method(:read)
    count = 0
    projection.define_singleton_method(:read) { |path| count += 1; read.call(path) }
    assert_equal "winner", @index.retrieve("book", mode: :hybrid)[:hits].first[:id]
    assert_operator count, :<=, 264
    File.unlink(winner)
    assert_empty @index.search("book")
    SQLite3::Database.open(files.grep(/sqlite3$/).first, readonly: true) do |db|
      assert_equal 513, db.get_first_value("SELECT count(*) FROM chunks")
    end
    File.unlink(@path)
    10.times { @index.search("dog") }
    SQLite3::Database.open(files.grep(/sqlite3$/).first, readonly: true) do |db|
      assert_equal 512, db.get_first_value("SELECT count(*) FROM chunks")
    end
  end
end

class SemanticIndexTest
  def test_stream_equivalence_to_dense_full_sort
    112.times do |i|
      text = ["dog", "book", "купить билет", "παλιό λιμάνι"][i % 4]
      note("n#{i}", "#{text} #{i}\n#{text}", lines: ["#{text} #{i}", text])
    end
    reader = index(model: "axes-grams-v1")
    assert_equal 225, reader.sync[:chunks]
    model = reader.instance_variable_get(:@model)
    chunks = reader.instance_variable_get(:@projection).call
    ["dog", "купить билет", "book 17", "παλιό λιμάνι", "???"].each do |q|
      query = model.encode(q)
      all = chunks.map do |key, (id, _, line, _)|
        score = model.cosine(query, model.encode(line).pack("e*").unpack("e*"))
        { chunk: key, id: id, score: score }
      end.select { |h| h[:score].positive? }.sort_by { |h| [-h[:score], h[:id], h[:chunk]] }
      expected = Index::Ranking.combine(chunks, Index::Ranking.lexical(q, chunks), all, 10)
      result = reader.retrieve(q, mode: :hybrid)
      assert_equal :hybrid, result[:mode]
      assert_equal expected, result[:hits]
      assert_equal all.first(10).map { |h| h[:chunk] }, reader.search(q).map { |h| h[:chunk] }
    end
  end
end
