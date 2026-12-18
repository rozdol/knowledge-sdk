# frozen_string_literal: true

require_relative "test_support"
require_relative "../agent_platform/health_fixture"

class StorageBackupTest < Minitest::Test
  def with_source
    original = KnowledgeSDK.config_path
    with_vault do |dir|
      parent = Pathname.new(dir).realpath
      KnowledgeSDK.config_path = parent.join("settings.yml").to_s
      KnowledgeSDK.configuration.save!
      with_schema_vault do |root|
        yield Pathname.new(root).realpath, parent.join("copy")
      end
    end
  ensure
    KnowledgeSDK.config_path = original
  end

  def test_wal_snapshot_with_external_database_and_corruption
    with_source do |root, target|
      path = target.dirname.join("external.sqlite3")
      db = StructuredDataset::Engine.new(vault_root: root, database_path: path)
      db.create("weight")
      storage = KnowledgeSDK::Storage.new(vault_root: root, database_path: path)
      db.database.with_connection do |conn|
        conn.execute("PRAGMA wal_autocheckpoint=0")
        conn.execute("UPDATE sde_datasets SET updated_at='synthetic-wal'")
        assert File.size?("#{path}-wal")
        result = storage.backup(target, expected: storage.plan.fetch("plan_sha256"))
        copy = target.join("dataset.sqlite3")
        SQLite3::Database.new(copy.to_s) do |sqlite|
          assert_equal "synthetic-wal", sqlite.get_first_value("SELECT updated_at FROM sde_datasets")
        end
        assert_equal 0o600, copy.stat.mode & 0o777
        copy.binwrite("corrupt")
        assert_raises(KnowledgeSDK::Error) { storage.verify(target, expected: result["manifest_sha256"]) }
      end
    end
  end

  def test_restored_health_data_and_both_capture_formats
    with_source do |root, target|
      writer = HealthReadFixture.build(root)
      graph = KnowledgeGraph::Engine.new(vault_root: root)
      graph.execute(KnowledgeGraph::CreateCapture.new(
        capture_id: "capture_00000000000000000000000001", kind: "note",
        title: "Synthetic note", body: "Original.", captured_at: FIXED_TIME.iso8601, source: "test"
      ))
      graph.execute(KnowledgeGraph::CreateCapture.new(
        capture_id: "capture_00000000000000000000000002", kind: "bookmark",
        title: "Synthetic link", body: "Original.", captured_at: FIXED_TIME.iso8601,
        url: "https://photo.example/article", canonical_url: "https://photo.example/article",
        domain: "photo.example", resource_type: "article", user_note: "Original.", fetch_status: "not_attempted"
      ))
      pending_store = KnowledgeExtraction::ProposalStore.new(vault_root: root, clock: -> { FIXED_TIME })
      pending = KnowledgeCapture::CaptureProposalBuilder.new(
        vault_root: root, proposal_store: pending_store, clock: -> { FIXED_TIME }
      ).create("source_type" => "chat", "content" => "I have an idea: automate synthetic reports.",
               "captured_at" => FIXED_TIME.iso8601, "sender" => "synthetic-user")
      proposal_id = pending.fetch("proposal_id")
      storage = KnowledgeSDK::Storage.new(vault_root: root)
      plan = storage.plan
      assert_empty plan["issues"]
      refute_includes JSON.generate(plan), HealthReadFixture::ANALYTE
      storage.backup(target, expected: plan["plan_sha256"])
      reader = StructuredDataset::Reader.new(vault_root: target.join("vault"), database_path: target.join("dataset.sqlite3"))
      %w[clinical_samples qualitative_samples].each do |name|
        assert_equal writer.query(name), reader.query(name)
      end
      restored_store = KnowledgeExtraction::ProposalStore.new(vault_root: target.join("vault"))
      assert_equal pending_store.load(proposal_id), restored_store.load(proposal_id)
      assert_nil restored_store.approval(proposal_id)
      assert_nil restored_store.submission(proposal_id)
      captures = KnowledgeCapture::Store.new(vault_root: target.join("vault")).all
      assert_equal [1, 2], captures.map { |item| item.data["schema_version"] }
      assert_equal ["Original.", "Original."], captures.map { |item| item.body.strip }
    end
  end

  def test_insufficient_space_before_creating_directory
    with_source do |root, target|
      storage = KnowledgeSDK::Storage.new(vault_root: root)
      plan = storage.plan
      assert_operator plan.fetch("estimated_backup_bytes"), :>, plan.fetch("bytes")
      storage.stub(:estimate, 10**30) do
        assert_raises(KnowledgeSDK::Error) { storage.backup(target, expected: plan["plan_sha256"]) }
      end
      refute target.exist?
    end
  end

  def test_managed_install_recover_delivery_and_downgrade
    with_source do |root, target|
      StructuredDataset::Engine.new(vault_root: root).create("weight")
      storage = KnowledgeSDK::Storage.new(vault_root: root)
      plan = storage.plan.fetch("plan_sha256")
      manifest = storage.backup(target, expected: plan).fetch("manifest_sha256")
      state = target.dirname.join("state")
      cli = lambda do |*args|
        code, output, error = run_cli(root.to_s, "storage", *args)
        assert_equal 0, code, error
        refute_includes output, "secret"
        JSON.parse(output)
      end
      assert_raises(KnowledgeSDK::Error) { storage.apply(state, expected: "0" * 64, backup: target, manifest: manifest) }
      refute state.exist?
      assert_equal "ready", cli.call("apply", state.to_s, plan, target.to_s, manifest)["mode"]
      session = storage.session(state)
      row = { "observed_at" => "2026-10-25T10:00:00Z", "weight_kg" => 71.5 }
      session.execute(:insert, "weight", row, operation_id: "managed-first")
      assert_raises(KnowledgeSDK::Error) { storage.rollback(state) }
      assert_equal 1, cli.call("recover", state.to_s)["pending_events"]
      session.outbox.drain
      queue = state.glob("*.outbox").fetch(0)
      saved = queue.binread
      queue.unlink
      assert_raises(KnowledgeSDK::Error) { storage.rollback(state) }
      File.open(queue, "wx", 0o600) { |io| io.write(saved) }
      assert_equal "legacy", cli.call("rollback", state.to_s)["mode"]
      assert_raises(KnowledgeSDK::Error) { storage.session(state) }
      assert_raises(KnowledgeGraph::TransactionError) { session.execute(:insert, "weight", row, operation_id: "managed-second") }
      assert_equal "ok", storage.status["status"]
    end
  end

  def test_killed_installation_resumes_on_either_side_of_commit
    skip "requires fork" unless Process.respond_to?(:fork)
    [false, true].each do |committed|
      with_source do |root, target|
        StructuredDataset::Engine.new(vault_root: root).create("weight")
        storage = KnowledgeSDK::Storage.new(vault_root: root)
        plan = storage.plan.fetch("plan_sha256")
        manifest = storage.backup(target, expected: plan).fetch("manifest_sha256")
        state = target.dirname.join("state")
        pid = fork do
          KnowledgeSDK::DatasetInsertLog.prepend(Module.new do
            define_method(:install!) do |**options|
              super(**options) if committed
              Process.kill("KILL", Process.pid)
            end
          end)
          storage.apply(state, expected: plan, backup: target, manifest: manifest)
          exit! 1
        end
        assert_equal Signal.list.fetch("KILL"), Process.wait2(pid).last.termsig
        assert_equal 0, storage.recover(state)["pending_events"]
        assert_equal "legacy", storage.rollback(state)["mode"]
      end
    end
  end

  def test_cli_snapshot_without_database
    with_source do |root, target|
      root.join(".hidden").binwrite("\xFF\x00".b)
      execute = lambda do |*args|
        code, output, error = run_cli(root.to_s, "storage", *args)
        assert_equal 0, code, error
        refute_includes output, root.to_s
        JSON.parse(output)
      end
      plan = execute.call("plan")
      result = execute.call("backup", target.to_s, plan.fetch("plan_sha256"))
      assert_equal result, execute.call("verify", target.to_s, result.fetch("manifest_sha256"))
      assert_equal "\xFF\x00".b, target.join("vault/.hidden").binread
      refute target.join("dataset.sqlite3").exist?
      assert_equal 0o700, target.stat.mode & 0o777
      assert_equal KnowledgeSDK.configuration.path.read, target.join("config.yml").read
    end
  end

  def test_rejects_stale_plan_unsafe_target_or_changed_backup
    with_source do |root, target|
      storage = KnowledgeSDK::Storage.new(vault_root: root)
      old = storage.plan["plan_sha256"]
      root.join("note.md").write("changed")
      assert_raises(KnowledgeSDK::Error) { storage.backup(target, expected: old) }
      refute target.exist?
      current = storage.plan["plan_sha256"]
      assert_raises(KnowledgeSDK::Error) { storage.backup(root.join("copy"), expected: current) }
      result = storage.backup(target, expected: current)
      target.join("vault/note.md").write("edited")
      assert_raises(KnowledgeSDK::Error) { storage.verify(target, expected: result["manifest_sha256"]) }
      root.join("link").make_symlink(target)
      assert_raises(KnowledgeSDK::Error) { storage.plan }
    end
  end
end
