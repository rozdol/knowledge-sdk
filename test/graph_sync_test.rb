# frozen_string_literal: true

require_relative "agent_platform/test_support"
require "sqlite3"

class GraphSyncTest < Minitest::Test
  Index = KnowledgeSDK::GraphIndex
  CAPTURE = "capture_00000000000000000000000001"

  def fixture
    saved = KnowledgeSDK.config_path
    override = KnowledgeSDK.instance_variable_get(:@dataset_path_override)
    KnowledgeSDK.dataset_path_override = nil
    Dir.mktmpdir do |home|
      KnowledgeSDK.config_path = File.join(home, "config.yml")
      with_schema_vault do |root|
        @root = Pathname.new(root).realpath
        @engine = create_base_entities(@root)
        @index = Index.new(vault_root: @root)
        @directory = @index.instance_variable_get(:@dir)
        @note = @root.join("note.md")
        @note.write("[[future]]")
        @index.build
        yield
      end
    end
  ensure
    KnowledgeSDK.config_path = saved
    KnowledgeSDK.dataset_path_override = override
  end

  def enable
    switches = { "dataset_db" => KnowledgeSDK.dataset_path(@root).to_s, "sync" => "after_commit",
                 "capture" => "indexed", "identity" => "indexed" }
    File.write(KnowledgeSDK.config_path, YAML.dump("graph_reads" => { @root.to_s => switches }))
  end

  def capture
    @engine.execute(KnowledgeGraph::CreateCapture.new(
      capture_id: CAPTURE, kind: "idea", title: "Test", body: "oldtoken [[note]]",
      source: "test", captured_at: FIXED_TIME.iso8601
    ))
  end

  def rows
    @index.send(:with_snapshot) do |snap|
      db = snap.instance_variable_get(:@db)
      names = db.execute("SELECT name FROM sqlite_master WHERE type='table'").flatten
      names.each_with_object({}) do |name, output|
        data = db.execute("SELECT * FROM #{name}")
        data = data.reject { |row| %w[generation audit_offset].include?(row.first) } if name == "index_metadata"
        output[name] = data.map { |row| JSON.generate(row) }.sort
      end
    end
  end

  def parity
    state = rows
    @index.rebuild
    assert_equal state, rows
    state
  end

  def test_external_edits_and_missed_events
    fixture do
      same = @index.status
      assert_equal same, @index.sync
      future = @root.join("future.md")
      future.write("old")
      @index.sync
      assert_equal 1, parity["backlinks"].size
      time = future.mtime
      future.write("new")
      File.utime(time, time, future)
      assert_equal "stale", @index.status["status"]
      @index.sync(changed_paths: ["irrelevant.md"])
      parity
      future.rename(@root.join("renamed.md"))
      @index.sync
      assert_empty parity["backlinks"]
      @note.write("[[renamed|alias]]")
      @index.sync
      assert_equal 1, parity["backlinks"].size
      @root.join("renamed.md").unlink
      @index.sync
      assert_empty parity["backlinks"]
      @note.chmod(0600)
      @note.chmod(0640) if @index.status["status"] == "ok"
      assert_equal "stale", @index.status["status"]
      @index.sync
      parity
    end
  end

  def test_commits_rewrite_only_changed_documents
    fixture do
      enable
      parsed = []
      trace = TracePoint.new(:call) do |event|
        parsed << event.binding.local_variable_get(:record).id if event.method_id == :add_entity &&
          event.defined_class == Index.const_get(:Projection)
      end
      trace.enable { capture }
      assert_empty parsed
      data = parity
      assert_equal 1, data["captures"].size
      path = @root.join("Captures/#{CAPTURE}.md")
      document = KnowledgeGraph::MarkdownDocument.parse(path.read)
      path.write(YAML.dump(document.frontmatter.merge("sensitivity" => "restricted")) + "---\n" +
                 document.body.sub("oldtoken", "newtoken"))
      @index.sync
      search = KnowledgeCapture::Search.new(vault_root: @root)
      assert_equal 0, search.query("oldtoken", include_restricted: true)["count"]
      assert_equal 0, search.query("newtoken")["count"]
      assert_equal 1, search.query("newtoken", include_restricted: true)["count"]
      parity
      path.unlink
      @index.sync
      assert_empty parity["captures"]
      assert_equal 0, search.query("newtoken", include_restricted: true)["count"]
    end
  end

  def test_merge_and_dependency_resolution
    fixture do
      enable
      other = RESTRICTED_PERSON_ID
      @engine.execute(KnowledgeGraph::CreateEntity.new(entity_type: "person", attributes: {
        id: other, name: "Other", tier: "active", sensitivity: "private", data_origin: "public"
      }))
      @engine.execute(KnowledgeGraph::MergeEntities.new(primary_id: PERSON_ID, secondary_id: other, human_approved: true))
      assert_equal PERSON_ID, KnowledgeGraph::GraphReader.new(vault_root: @root).find(other).id
      parity
      person = @root.join(KnowledgeGraph::GraphReader.new(vault_root: @root).find(PERSON_ID).relative_path)
      person.rename(@root.join("People/renamed.md"))
      @index.sync
      parity
      @root.join("People/renamed.md").rename(person)
      @index.sync
      parity
    end
  end

  def test_failed_publication_never_undoes_success
    fixture do
      enable
      File.open(@directory) do |dir|
        dir.flock(File::LOCK_EX)
        assert capture.success?
        assert_equal "stale", @index.verify["status"]
      end
      assert @root.join("Captures/#{CAPTURE}.md").file?
      assert_equal "ok", @index.sync["status"]
      @note.write("---\nbad")
      original = @directory.join("current.json").binread
      assert_raises(Index::Error) { @index.sync }
      assert_equal original, @directory.join("current.json").binread
      @note.write("ok")
      @index.sync
      parity
    end
  end

  def test_concurrent_reader_drift_repair_and_configuration
    fixture do
      original = @index.status
      @index.send(:with_snapshot) do |snap|
        fresh = Thread.new { @index.rebuild }.value
        assert_equal original["generation"], snap.generation
        refute_equal fresh, original
      end
      @note.write("change")
      @index.singleton_class.prepend(Module.new do
        def generate(*args, **kwargs)
          super(*args, **kwargs).tap { @root.join("note.md").write("raced") }
        end
      end)
      assert_raises(Index::Error) { @index.sync }
      @index = Index.new(vault_root: @root)
      @index.sync
      pointer = @directory.join("current.json")
      gen = @index.status.fetch("generation")
      @directory.join("#{gen}.sqlite3").binwrite("broken")
      @index.sync
      parity
      pointer.write("broken")
      @index.sync
      parity
      @root.join("_System/Schema/new").write("schema")
      out = StringIO.new
      assert_equal 0, KnowledgeGraph::CLI.run(["--vault", @root.to_s, "index", "sync"], out: out, err: out)
      assert_equal "ok", JSON.parse(out.string)["status"]
      parity
    end
  end
end
