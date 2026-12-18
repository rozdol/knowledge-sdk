# frozen_string_literal: true

require_relative "test_helper"
require "sqlite3"

class GraphIndexTest < Minitest::Test
  Index = KnowledgeSDK::GraphIndex
  ID = "capture_01KZAF0000QG5K6E7P8R9S0T2V"

  def fixture
    saved = KnowledgeSDK.config_path
    Dir.mktmpdir do |home|
      KnowledgeSDK.config_path = File.join(home, "config.yml")
      with_schema_vault do |root|
        @root = Pathname.new(root).realpath
        @index = Index.new(vault_root: @root)
        @dir = @index.instance_variable_get(:@dir)
        @note = @root.join("note.md")
        @note.write("private phrase")
        @engine = KnowledgeGraph::Engine.new(vault_root: root)
        yield
      end
    end
  ensure
    KnowledgeSDK.config_path = saved
  end

  def vault_hash
    Dir.glob(@root.join("**/*").to_s, File::FNM_DOTMATCH).sort.select { |p| File.file?(p) }.map do |path|
      [path, File.mtime(path), Digest::SHA256.file(path).hexdigest]
    end
  end

  def capture(id = ID, sensitivity = "private")
    @engine.execute(KnowledgeGraph::CreateCapture.new(
      capture_id: id, kind: "idea", title: "Ёлка café", body: "secretword [[note]]",
      captured_at: "2026-08-06T12:00:00Z", language: "ru", source: "test", sensitivity: sensitivity
    ))
  end

  def test_projection_and_parity
    fixture do
      a, b = %w[A B].map { |suffix| "person_01K1D9VB96W7CS7F4M7K8Q2Z0#{suffix}" }
      [a, b].each do |id|
        attrs = { id: id, name: "Person#{id[-1]}", tier: "active", sensitivity: "private", data_origin: "public" }
        attrs.merge!(is_self: true, emails: ["private@example.test"], aliases: ["SecretAlias"]) if id == a
        @engine.execute(KnowledgeGraph::CreateEntity.new(entity_type: "person", attributes: attrs))
      end
      edge = @engine.execute(KnowledgeGraph::AddRelationship.new(source: a, predicate: "knows", target: b))
      @engine.execute(KnowledgeGraph::RemoveRelationship.new(relationship_id: edge.entity_ids.first))
      capture
      capture(ID.sub("2V", "3V"), "restricted")
      before = vault_hash
      gen = @index.build.fetch("generation")
      assert_equal before, vault_hash
      path = @dir.join("#{gen}.sqlite3")
      assert_equal 0600, path.stat.mode & 0777
      bytes = path.binread
      %w[secretword private@example.test SecretAlias].each { |term| refute bytes.include?(term) }
      SQLite3::Database.open(path.to_s, readonly: true) do |db|
        assert_equal [[a, "knows", b, "retracted"]], db.execute("SELECT subject_id,predicate,object_id,status FROM relationships")
        assert_equal 3, db.get_first_value("SELECT count(*) FROM entities")
        assert_equal 1, db.get_first_value("SELECT count(*) FROM identifiers WHERE kind='email'")
        assert_equal 1, db.get_first_value("SELECT count(*) FROM aliases WHERE field='aliases'")
        assert_equal 2, db.get_first_value("SELECT count(*) FROM backlinks WHERE target='note.md'")
      end
      records = KnowledgeCapture::Store.new(vault_root: @root).all
      search = KnowledgeCapture::Search.new(vault_root: @root)
      @index.send(:with_snapshot) do |snapshot|
        ["елка", "cafe\u0301 secretword", "", "missing"].each do |q|
          expected = search.typed_matches(captures: records.reject { |r| r.sensitivity == "restricted" }, query: q)
          assert_equal expected.map { |r, score| [r.id, score] }, snapshot.capture_matches(q, full_access_ids: records.map(&:id))
          assert_empty snapshot.capture_matches(q, full_access_ids: [])
        end
      end
    end
  end

  def test_cli_and_pending
    fixture do
      %w[status build status verify rebuild rollback].each_with_index do |command, i|
        out = StringIO.new
        status = KnowledgeGraph::CLI.run(["--vault", @root.to_s, "index", command], out: out, err: out)
        assert_equal i.zero? ? 1 : 0, status, out.string
        assert_equal i.zero? ? "missing" : "ok", JSON.parse(out.string)["status"]
        refute_includes out.string, @root.to_s
        refute @dir.exist? if i.zero?
      end
      marker = KnowledgeSDK::StorageGate.marker(@root)
      marker.dirname.mkpath
      marker.write("pending")
      %i[status verify rebuild rollback build].each do |method|
        assert_raises(KnowledgeSDK::StorageGate::Unavailable) { @index.public_send(method) }
      end
    end
  end

  def test_invalid_inputs_preserve_pointer
    fixture do
      capture
      initial = @index.build
      pointer = @dir.join("current.json")
      original = pointer.binread
      duplicate = @root.join("Captures/duplicate.md")
      duplicate.write(@root.join("Captures/#{ID}.md").read)
      assert_raises(Index::Error) { @index.rebuild }
      duplicate.write("---\nprivate phrase")
      failure = assert_raises(Index::Error) { @index.rebuild }
      refute_includes failure.message, "private phrase"
      duplicate.unlink
      assert_equal original, pointer.binread
      assert_equal initial, @index.verify
      pointer.write("bad")
      refute_equal "ok", @index.status["status"]
      assert_equal "ok", @index.rebuild["status"]
    end
  end

  def test_stale_repair_and_rollback
    fixture do
      first = @index.build
      time = @note.mtime
      @note.write("private pHrase")
      File.utime(time, time, @note)
      assert_equal "stale", @index.verify["status"]
      assert_raises(Index::Error) { @index.send(:with_snapshot) { flunk } }
      second = @index.rebuild
      refute_equal first, second
      assert_raises(Index::Error) { @index.rollback }
      assert_equal second, @index.status
      third = @index.rebuild
      @dir.join("#{third['generation']}.sqlite3").binwrite("corrupt")
      assert_equal "index_checksum", @index.verify["status"]
      assert_equal second, @index.rollback
      assert_equal second, @index.verify
      @note.rename(@root.join("other.md"))
      assert_equal "stale", @index.status["status"]
    end
  end

  def test_locks_and_pinned_reader
    fixture do
      capture
      first = @index.build
      File.open(@dir) do |lock|
        lock.flock(File::LOCK_EX)
        assert_equal "index_busy", assert_raises(Index::Error) { @index.rebuild }.message
        assert_equal first, @index.status
      end
      @index.send(:with_snapshot) do |reader|
        newest = Thread.new { @index.rebuild; @index.rebuild }.value
        assert_equal newest, @index.verify
        assert_equal first["generation"], reader.generation
        assert_equal [[ID, 4.0]], reader.capture_matches("елка", full_access_ids: [ID])
      end
    end
  end

  def test_source_change_during_build
    fixture do
      initial = @index.build
      note = @note
      @index.singleton_class.prepend(Module.new do
        define_method(:generate) do |secret|
          super(secret).tap { note.write("drift") }
        end
      end)
      assert_equal "stale", assert_raises(Index::Error) { @index.rebuild }.message
      @note.write("private phrase")
      assert_equal initial, @index.verify
    end
  end

  def test_paths_permissions_and_schema
    fixture do
      KnowledgeSDK.config_path = @root.join("nested/config").to_s
      assert_raises(Index::Error) { Index.new(vault_root: @root).build }
      refute @root.join("nested").exist?
      link = @root.join("alias.md")
      File.symlink(@note, link)
      assert_raises(Index::Error) { @index.build }
      link.unlink
      @index.build
      @dir.chmod(0755)
      assert_equal "unsafe_index_permissions", @index.status["status"]
      @dir.chmod(0700)
      @root.join("_System/Schema/change").write("changed")
      assert_equal "stale", @index.status["status"]
    end
  end

  def test_sigkill_publication_matrix
    fixture do
      @index.build
      %i[sql db_rename db_synced pointer_rename pointer_synced].each do |stage|
        before = @index.verify
        pid = fork do
          kill_at = ->(point) { Process.kill("KILL", Process.pid) if stage == point }
          Index.const_get(:Projection).prepend(Module.new do
            define_method(:insert) { |*args| super(*args).tap { kill_at.call(:sql) } }
          end)
          File.singleton_class.prepend(Module.new do
            define_method(:rename) do |src, dst|
              super(src, dst).tap { kill_at.call(dst.to_s.end_with?(".sqlite3") ? :db_rename : :pointer_rename) }
            end
          end)
          @index.singleton_class.prepend(Module.new do
            define_method(:sync_directory) do
              super().tap do
                @syncs = (@syncs || 0) + 1
                kill_at.call(@syncs == 1 ? :db_synced : :pointer_synced)
              end
            end
          end)
          @index.rebuild
          exit! 1
        end
        assert_equal Signal.list["KILL"], Process.wait2(pid).last.termsig
        after = @index.verify
        assert_equal "ok", after["status"]
        assert_equal stage.to_s.start_with?("pointer"), before != after
        @index.rebuild
        assert_equal 2, @dir.children.count { |p| p.extname == ".sqlite3" }
        refute @dir.children.any? { |p| p.basename.to_s.start_with?("building-", "pending-") }
      end
    end
  end

  def test_separate_vaults_tamper_and_key_loss
    fixture do
      capture
      initial = @index.build
      with_vault do |other|
        FileUtils.cp_r(@root.join("Captures"), other)
        second = Index.new(vault_root: other)
        assert_equal "missing", second.status["status"]
        second.build
        assert_equal initial, @index.verify
        FileUtils.cp(@dir.join("current.json"), second.instance_variable_get(:@pointer))
        assert_equal "index_invalid_manifest", second.verify["status"]
        assert_equal "ok", second.rebuild["status"]
      end
      @dir.join("key").binwrite("")
      assert_equal "index_invalid_key", @index.status["status"]
      assert_equal "ok", @index.rebuild["status"]
      assert_equal "ok", @index.verify["status"]
    end
  end

  def test_failed_pointer_write_and_sidecar
    fixture do
      initial = @index.build
      sidecar = @dir.join("#{initial.fetch('generation')}.sqlite3-wal")
      sidecar.write("invalid")
      assert_equal "index_sidecar", @index.status["status"]
      sidecar.unlink
      @index.singleton_class.prepend(Module.new do
        def atomic(path, bytes)
          raise Errno::ENOSPC if path == @pointer
          super
        end
      end)
      assert_raises(Index::Error) { @index.rebuild }
      assert_equal initial, @index.verify
    end
  end

  def test_initial_build_crash
    fixture do
      pid = fork do
        @index.singleton_class.prepend(Module.new do
          def check_source(entry)
            super
            Process.kill("KILL", Process.pid)
          end
        end)
        @index.build
        exit! 1
      end
      assert_equal Signal.list["KILL"], Process.wait2(pid).last.termsig
      assert_equal "missing", @index.status["status"]
      assert_equal "ok", @index.build["status"]
      assert_equal 1, @dir.children.count { |p| p.extname == ".sqlite3" }
    end
  end
end
