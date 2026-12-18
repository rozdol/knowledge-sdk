# frozen_string_literal: true

require_relative "dataset/test_support"
require "open3"

class LocalMigrationTest < Minitest::Test
  Local = KnowledgeSDK::LocalMigration
  Error = KnowledgeSDK::Error
  SCRIPT = File.expand_path("../bin/kg-migrate-local", __dir__).freeze

  def setup
    @tmp = Pathname.new(Dir.mktmpdir("local-migration")).realpath
    @old_config = KnowledgeSDK.instance_variable_get(:@config_path)
    @old_db = ENV.delete("KG_DATASET_DB")
    @config = @tmp.join("config.yml")
    @config.write("version: 1\n")
    KnowledgeSDK.config_path = @config.to_s
    @root = @tmp.join("Локальная копия")
    @root.mkdir
    @db = dataset_engine(@root).database.path
    @note = @root.join("Note.md")
    @note.write("Synthetic note\n")
    @home = @tmp.join(".knowledge-sdk/local-migrations", Digest::SHA256.hexdigest(@root.to_s))
  end

  def teardown
    KnowledgeSDK.config_path = @old_config
    ENV["KG_DATASET_DB"] = @old_db
    FileUtils.remove_entry_secure(@tmp)
  end

  def driver(root = @root)
    Dir.stub(:home, @tmp.to_s) { Local.new(vault_root: root) }
  end

  def cli(*args, db: nil)
    Open3.capture3({ "HOME" => @tmp.to_s, "KG_CONFIG" => @config.to_s, "KG_DATASET_DB" => db },
                   RbConfig.ruby, SCRIPT, *args.map(&:to_s), stdin_data: "")
  end

  def invoke(*args)
    stdout, stderr, status = cli(*args)
    assert status.success?, stderr
    JSON.parse(stdout)
  end

  def test_one_command_no_keys_repeat_and_rollback_preserve_changes
    assert_equal "eligible", invoke("--check", "--vault", @root)["mode"]
    refute @home.exist?
    report = invoke(@root)
    assert_equal "ready", report.fetch("mode")
    state = @home.join("state/state.json")
    data = JSON.parse(state.read)
    refute data.key?("secret")
    assert_equal Local::PROFILE, data["integrity"]
    assert_equal 0, @home.stat.mode & 0o077
    before = Pathname.new(report.fetch("backup"))
    assert_equal @note.read, before.join("vault/Note.md").read
    refute before.join("config.yml").exist?
    assert_equal 0, before.join("dataset.sqlite3").stat.mode & 0o077
    assert_empty dataset_engine(@root).list
    @note.write("New note\n")
    again = invoke("--vault", @root)
    assert_equal report["migration_id"], again["migration_id"]
    assert again["already_ready"]
    assert_equal 1, @home.children.count { |p| p.basename.to_s.start_with?("before-") }
    result = invoke("--rollback", @root)
    assert_equal "legacy", result["mode"]
    assert_equal @note.read, Pathname.new(result["latest"]).join("vault/Note.md").read
    assert_equal "New note\n", @note.read
    assert_equal "Synthetic note\n", before.join("vault/Note.md").read
    assert_equal result, invoke("--rollback", @root).merge("pending_events" => 0)
    assert_raises(Error) { driver.local_session }
  end

  def test_keyless_operations_preserve_rows_and_require_delivery_before_return
    with_schema_vault do |path|
      root = Pathname.new(path).realpath
      writer = dataset_engine(root)
      writer.create("weight")
      writer.insert("weight", { observed_at: "2026-01-02T03:04:05Z", weight_kg: 73.1 })
      original = writer.query("weight")
      local = driver(root)
      OpenSSL::HMAC.stub(:hexdigest, ->(*) { flunk "unexpected HMAC" }) do
        OpenSSL::HMAC.stub(:digest, ->(*) { flunk "unexpected key" }) do
          assert_equal "ready", local.run["mode"]
          session = local.local_session
          assert_equal original, session.writer.query("weight")
          args = [:insert, "weight", { observed_at: "2026-01-03T03:04:05Z", weight_kg: 72.9 }]
          session.execute(*args, operation_id: "synthetic-1")
          assert session.execute(*args, operation_id: "synthetic-1").replayed
          error = assert_raises(Error) { local.run(:rollback) }
          assert_match(/outstanding events/, error.message)
          assert_equal 1, session.outbox.drain.size
          assert_equal "legacy", local.run(:rollback)["mode"]
          assert_equal 2, dataset_engine(root).query("weight").size
        end
      end
    end
  end

  def test_reject_unsafe_paths_overrides_open_handles_markers_and_overlapping_installers
    refute cli.last.success?
    refute cli(@root, "--rollback").last.success?
    refute cli(@root, db: @tmp.join("external.sqlite3").to_s).last.success?
    refute cli(@tmp).last.success?
    link = @root.join("link")
    File.symlink(@note, link)
    assert_raises(Error) { driver.run }
    link.unlink
    File.link(@db, link)
    assert_raises(Error) { driver.run }
    link.unlink
    File.open(@db.dirname) do |directory|
      directory.flock(File::LOCK_EX)
      assert_raises(Error) { driver.run }
    end
    if %w[/usr/sbin/lsof /usr/bin/lsof /sbin/lsof].any? { |p| File.executable?(p) }
      File.open(@db) { assert_raises(Error) { driver.run } }
    end
    marker = KnowledgeSDK::StorageGate.marker(@root)
    FileUtils.mkdir_p(marker.dirname)
    marker.write("pending")
    assert_raises(KnowledgeSDK::StorageGate::Unavailable) { driver.run }
    assert_equal "pending", marker.read
    refute @home.exist?
  end

  def test_no_bootstrap_or_writes_to_protected_stub_or_linked_state
    stub = @tmp.join("stub")
    stub.mkdir
    protected_dir = stub.join(".knowledge")
    protected_dir.mkdir(0o555)
    assert_raises(Error) { driver(stub).run }
    assert_empty protected_dir.children
    external = @tmp.join("external")
    external.mkdir
    File.symlink(external, @tmp.join(".knowledge-sdk"))
    assert_raises(Error) { driver.run }
    assert_empty external.children
    assert_equal "ok", driver.preflight.fetch("status")
  ensure
    protected_dir.chmod(0o700) if protected_dir && protected_dir.directory?
  end

  def test_corruption_and_wrong_profile_fail_closed
    local = driver
    result = local.run
    protected_driver = KnowledgeSDK::Storage::Pilot.new(vault_root: @root)
    assert_raises(Error) { protected_driver.session(result["state"]) }
    assert_raises(Error) { protected_driver.preflight }
    assert_raises(Error) { protected_driver.rollback(result["state"]) }
    backup = Pathname.new(result["backup"])
    backup.join("vault/Note.md").write("Corrupt")
    [:check, :apply, :rollback].each { |action| assert_raises(Error) { driver.run(action) } }
    assert_equal "ready", JSON.parse(@home.join("state/state.json").read)["mode"]
    assert_equal "Synthetic note\n", @note.read
  end

  def test_protected_state_cannot_be_adopted
    pilot = KnowledgeSDK::Storage::Pilot.new(vault_root: @root)
    plan = pilot.preflight.fetch("plan_sha256")
    before = @tmp.join("protected")
    manifest = pilot.snapshot(before, expected: plan, writers_stopped: true).fetch("manifest_sha256")
    state = @tmp.join("secure-state")
    pilot.migrate(state, expected: plan, backup: before, manifest: manifest, writers_stopped: true)
    assert_raises(Error) { driver.session(state) }
    assert_raises(Error) { driver.run }
    assert pilot.session(state)
    refute @home.exist?
  end

  def test_aborted_first_state_publication
    state = @home.join("state")
    FileUtils.mkdir_p(state, mode: 0o700)
    scratch = state.join(".orchestration-test.tmp")
    File.open(scratch, "wx", 0o600) { |io| io.write("partial") }
    assert_equal "ready", driver.run["mode"]
    assert_equal "partial", @home.glob("interrupted-*/.orchestration-test.tmp").first.read
  end

  def test_killed_during_transaction_restarts_without_replacing_backup
    skip "requires POSIX signals" unless Signal.list.key?("KILL")
    code = <<~RUBY
      KnowledgeSDK::DatasetOperations.prepend(Module.new do
        def install_on!(connection)
          super
          Process.kill("KILL", Process.pid)
        end
      end)
      KnowledgeSDK::LocalMigration.new(vault_root: ARGV.fetch(0)).run
    RUBY
    _out, err, status = Open3.capture3({ "HOME" => @tmp.to_s, "KG_CONFIG" => @config.to_s },
      RbConfig.ruby, "-I", File.expand_path("../lib", __dir__), "-rknowledge_graph", "-e", code, @root.to_s)
    assert_equal Signal.list["KILL"], status.termsig, err
    state = JSON.parse(@home.join("state/state.json").read)
    assert_equal "installing", state["mode"]
    @note.write("Concurrent edit")
    assert_raises(Error) { driver.run }
    assert_equal "Concurrent edit", @note.read
    @note.write("Synthetic note\n")
    result = invoke(@root)
    assert_equal "ready", result.fetch("mode")
    assert_equal state["postflight_backup"], result.fetch("backup")
    assert_equal state["migration_id"], result.fetch("migration_id")
  end

  def test_resume_on_both_sides_of_sqlite_commit
    [:before, :after].each do |point|
      root = @tmp.join(point.to_s)
      root.mkdir
      dataset_engine(root)
      local = driver(root)
      if point == :before
        local.define_singleton_method(:derive) { |*| raise "interrupted" }
      else
        local.define_singleton_method(:finish_install) { |*| raise "interrupted" }
      end
      assert_raises(RuntimeError) { local.run }
      assert_raises(Error) { driver(root).run(:check) }
      report = driver(root).run
      assert_equal "ready", report["mode"]
      assert report["resumed"]
      assert_equal report["migration_id"], driver(root).run["migration_id"]
    end
  end
end
