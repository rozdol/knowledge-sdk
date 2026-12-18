# frozen_string_literal: true
require_relative "app_test"
require_relative "read_snapshot"
require_relative "performance/fixture_batch"
require_relative "browser/finance_fixture"
require_relative "../../../test/agent_platform/health_fixture"
require_relative "../../../test/agent_platform/operational_fixture"

class DashboardIntegratedAcceptanceTest < DashboardAppTest
  GRANTS = %w[graph:read capture:read intelligence:read activity:read dataset:read finance:read health:read orchestration:read notification:read].freeze
  def self.runnable_methods
    super.grep(/\Atest_p7_/)
  end

  def provision_secret(operator, secret)
    path = File.join(operator, "restart-secret")
    File.write(path, secret, mode: "w", perm: 0o600)
    path
  end

  def test_p7_logical_snapshot_detects_committed_wal_rows_without_main_file_changes
    with_vault do |root|
      path = File.join(root, "synthetic.sqlite3")
      db = SQLite3::Database.new(path)
      db.execute("PRAGMA journal_mode = WAL")
      db.execute("PRAGMA wal_autocheckpoint = 0")
      db.execute("CREATE TABLE synthetic (value TEXT)")
      db.execute("INSERT INTO synthetic VALUES ('before')")
      before = DashboardReadSnapshot.capture(root, database_path: path)
      assert_equal [["before"]], before.fetch("database").fetch("rows").fetch("synthetic")
      compact = DashboardReadSnapshot.capture(root, database_path: path, digest_database: true)
      assert_equal({ "synthetic" => 1 }, compact.fetch("database").fetch("rows"))
      assert_match(/\A[0-9a-f]{64}\z/, compact.fetch("database").fetch("sha256"))
      main = File.binread(path)
      db.execute("UPDATE synthetic SET value = 'changed'")
      changed = DashboardReadSnapshot.logical_digest(path)
      assert_equal compact.fetch("database").fetch("rows"), changed.fetch("rows")
      refute_equal compact.fetch("database").fetch("sha256"), changed.fetch("sha256")
      db.execute("UPDATE synthetic SET value = 'before'")
      assert_equal compact.fetch("database").fetch("sha256"), DashboardReadSnapshot.logical_digest(path).fetch("sha256")
      db.execute("INSERT INTO synthetic VALUES ('after')")
      after = DashboardReadSnapshot.capture(root, database_path: path)
      assert_equal main, File.binread(path)
      assert_equal before.fetch("files"), after.fetch("files")
      refute_equal before.fetch("database"), after.fetch("database")
      assert_equal [["after"], ["before"]], after.fetch("database").fetch("rows").fetch("synthetic")
      compact_after = DashboardReadSnapshot.capture(root, database_path: path, digest_database: true)
      refute_equal compact.fetch("database").fetch("sha256"), compact_after.fetch("database").fetch("sha256")
      assert_equal({ "synthetic" => 2 }, compact_after.fetch("database").fetch("rows"))
      db.execute("CREATE INDEX synthetic_value ON synthetic (value)")
      refute_equal compact_after.fetch("database").fetch("sha256"), DashboardReadSnapshot.logical_digest(path).fetch("sha256")
    ensure
      db&.close
    end
  end

  def test_p7_dependency_budgets_ignore_unread_history_and_bound_consumed_sources
    with_app(grants: GRANTS) do |root, app, secret, settings, _advance|
      create_base_entities(root)
      DashboardFinanceFixture.build(root)
      HealthReadFixture.build(root)
      cookie, = login(app, secret)
      routes = ["contacts", "captures", "finance/positions?owner_id=#{DashboardFinanceFixture::OWNER}",
        "health/labs?subject_id=#{HealthReadFixture::SUBJECT}"]
      baseline = routes.map { |route| JSON.parse(request(app, "GET", "/api/v1/#{route}", cookie: cookie).body).values_at("status", "data") }
      path = File.join(root, KnowledgeSDK::RUNTIME_PATH, "receipts", "synthetic-large-history.json")
      KnowledgeOrchestration::AtomicFile.write_json(path, { synthetic: "x" * (32 * 1024 * 1024) })
      before = DashboardReadSnapshot.capture(root, database_path: settings.dataset_path)
      assert_equal baseline, routes.map { |route| JSON.parse(request(app, "GET", "/api/v1/#{route}", cookie: cookie).body).values_at("status", "data") }
      refute_includes request(app, "GET", "/api/v1/activity", cookie: cookie).body, "source_bound_reached"
      assert_equal before, DashboardReadSnapshot.capture(root, database_path: settings.dataset_path)
      # Activity really reads audit/proposal history; it retains the same limit.
      audit = File.join(root, KnowledgeSDK::RUNTIME_PATH, "audit.jsonl")
      original = File.binread(audit)
      File.open(audit, "a") { |file| file.write(JSON.generate(synthetic: "x" * (32 * 1024 * 1024)) + "\n") }
      response = JSON.parse(request(app, "GET", "/api/v1/activity", cookie: cookie).body)
      assert_equal "unavailable", response.fetch("status")
      assert_nil response["data"]
      assert_includes response.fetch("completeness").fetch("limitations").map { |item| item.fetch("code") }, "source_bound_reached"
      File.binwrite(audit, original)
      # Actual Markdown sources still share the original 32 MiB bound.
      File.write(File.join(root, "synthetic-large-source.md"), "x" * (32 * 1024 * 1024))
      routes.each do |route|
        body = JSON.parse(request(app, "GET", "/api/v1/#{route}", cookie: cookie).body)
        assert_equal "unavailable", body["status"]
        assert_nil body["data"]
        assert_includes body.fetch("completeness").fetch("limitations").map { |item| item.fetch("code") }, "source_bound_reached"
      end
    end
  end

  def test_p7_replay_reuse_is_request_local_and_new_sqlite_inputs_are_revalidated
    with_app(grants: GRANTS) do |root, app, secret, settings, _advance|
      DashboardFinanceFixture.build(root, now: Time.utc(2026, 10, 25, 12))
      cookie, = login(app, secret)
      path = "/api/v1/finance/positions?owner_id=#{DashboardFinanceFixture::OWNER}&as_of=2026-10-25"
      original = KnowledgeFinance::Projection.method(:new)
      builds = 0
      # Minitest 5.11 forwards stub keywords as a positional Hash on Ruby 4.
      factory = lambda do |options = {}, **arguments|
        builds += 1
        original.call(**options.merge(arguments))
      end
      KnowledgeFinance::Projection.stub(:new, factory) do
        2.times do |index|
          response = JSON.parse(request(app, "GET", path, cookie: cookie).body)
          assert_includes %w[ok partial], response.fetch("status")
          assert_equal index + 1, builds, "identical replay is shared only inside each HTTP request"
        end
        writer = StructuredDataset::Engine.new(vault_root: root)
        row = writer.query("finance_events", limit: 100).find { |event| event["operation"] == "BUY" }
        services = app.instance_variable_get(:@bridge).gateway.instance_variable_get(:@services)
        reads = 0
        services.instance_variable_set(:@dataset_engine_factory, lambda do |snapshot|
          reads += 1
          if reads == 2
            # Synthetic external mutation between consistency reads. The second
            # fresh input hash must invalidate replay reuse and validate again.
            # Deliberate test-only corruption: ordinary SDK updates correctly
            # refuse append-only Finance history, so emulate an outside DB edit.
            writer.database.with_connection do |connection|
              connection.execute("UPDATE finance_events SET metadata = ? WHERE row_id = ?",
                [JSON.generate(row.fetch("metadata").merge("asset_contract_digest" => "synthetic-invalid-contract")), row.fetch("row_id")])
            end
          end
          settings.reader(graph_snapshot: snapshot)
        end)
        response = JSON.parse(request(app, "GET", path, cookie: cookie).body)
        assert_equal "unavailable", response.fetch("status"), response.inspect
        assert_nil response["data"]
        assert_includes response.fetch("completeness").fetch("limitations").map { |item| item.fetch("code") }, "finance_history_invalid"
        assert_operator builds, :>, 3
      end
    end
  end

  def test_p7_finance_without_crm_uses_only_installed_domain_metadata
    with_app(schema: false, grants: GRANTS) do |root, app, secret, settings, _advance|
      DashboardFinanceFixture.build(root, now: Time.utc(2026, 10, 25, 12))
      before = DashboardReadSnapshot.capture(root, database_path: settings.dataset_path)
      cookie, = login(app, secret)
      scopes = JSON.parse(request(app, "GET", "/api/v1/finance/scopes", cookie: cookie).body)
      assert_equal [DashboardFinanceFixture::OWNER], scopes.fetch("data").fetch("owners").map { |owner| owner.fetch("id") }
      response = request(app, "GET", "/api/v1/finance/positions?owner_id=#{DashboardFinanceFixture::OWNER}", cookie: cookie)
      assert_equal 200, response.status
      assert_includes %w[ok partial], JSON.parse(response.body).fetch("status")
      contacts = JSON.parse(request(app, "GET", "/api/v1/contacts", cookie: cookie).body)
      assert_equal "unavailable", contacts.fetch("status")
      assert_includes contacts.fetch("completeness").fetch("limitations").map { |item| item.fetch("code") }, "contact_schema_unsupported"
      assert_equal before, DashboardReadSnapshot.capture(root, database_path: settings.dataset_path)
    end
  end

  def test_p7_fixture_batches_keep_candidate_validation_atomicity_and_receipts
    with_app do |root, _app, _secret, _settings, _advance|
      engine = KnowledgeGraph::Engine.new(vault_root: root)
      valid = KnowledgeGraph::CreateEntity.new(entity_type: "person", attributes: {
        id: PERSON_ID, name: "Synthetic batch member", tier: "active", sensitivity: "private", data_origin: "public"
      })
      invalid = KnowledgeGraph::CreateEntity.new(entity_type: "person", attributes: { id: RESTRICTED_PERSON_ID, name: "Invalid missing required fields" })
      assert_raises(KnowledgeGraph::ValidationError) { DashboardPerformance.stage_fixture(engine, [valid, invalid]) }
      assert_empty Dir.glob(File.join(root, "People", "*.md"))
      first = DashboardPerformance.stage_fixture(engine, [valid])
      before = DashboardReadSnapshot.capture(root)
      second = DashboardPerformance.stage_fixture(engine, [valid])
      assert second.replayed
      assert_equal first.changed_paths, second.changed_paths
      assert_equal before["files"].select { |path, _| path.end_with?(".md") }, DashboardReadSnapshot.capture(root)["files"].select { |path, _| path.end_with?(".md") }
    end
  end

  def test_p7_integrated_domains_logical_nonmutation_and_permission_change
    with_vault do |operator|
      config = File.join(operator, "schedules.yml")
      File.write(config, "schema_version: 1\nschedules: []\n", mode: "w", perm: 0o600)
      with_app(grants: GRANTS, operator_settings: { schedule_config: config, execution_timezone: "Europe/Berlin" }) do |root, app, secret, settings, _advance|
        create_base_entities(root, restricted: true)
        DashboardFinanceFixture.build(root)
        HealthReadFixture.build(root)
        OperationalFixture.build(root, operator)
        before = DashboardReadSnapshot.capture(root, database_path: settings.dataset_path)
        refute before.fetch("files").keys.any? { |path| path.start_with?("/.knowledge/datasets.sqlite3") }
        assert_equal 3, before.fetch("database").fetch("version")
        refute_empty before.fetch("database").fetch("schema")
        assert_operator before.fetch("database").fetch("rows").fetch("clinical_samples").length, :>, 0
        cookie, csrf = login(app, secret)
        routes = ["dashboard/availability", "dashboard/overview", "search?q=Ada", "contacts", "contacts/top", "captures", "activity",
          "finance/scopes", "finance/positions?owner_id=#{DashboardFinanceFixture::OWNER}", "finance/transactions?owner_id=#{DashboardFinanceFixture::OWNER}",
          "finance/net-worth?owner_id=#{DashboardFinanceFixture::OWNER}", "finance/pnl?owner_id=#{DashboardFinanceFixture::OWNER}",
          "finance/liabilities?owner_id=#{DashboardFinanceFixture::OWNER}", "health/labs?scopes=true", "health/labs?subject_id=#{HealthReadFixture::SUBJECT}",
          "health/labs/series?subject_id=#{HealthReadFixture::SUBJECT}&analyte=#{URI.encode_www_form_component(HealthReadFixture::ANALYTE)}",
          "automation/schedules", "automation/jobs?status=failed", "notifications"]
        routes.each do |route|
          response = request(app, "GET", "/api/v1/#{route}", cookie: cookie)
          assert_equal 200, response.status, "#{route}: #{response.body}"
          assert_includes %w[ok empty partial unavailable], JSON.parse(response.body)["status"]
          assert_equal "no-store", response["cache-control"]
          assert_operator response.body.bytesize, :<=, 1_048_576
          [root, secret, "never expose", "private-synthetic.pdf", "Secret Example"].each { |text| refute_includes response.body, text }
        end
        assert_equal before, DashboardReadSnapshot.capture(root, database_path: settings.dataset_path)
        # A canonical sensitivity change must affect a previously warmed view.
        warmed = JSON.parse(request(app, "GET", "/api/v1/contacts?limit=1", cookie: cookie).body)
        cursor = warmed.dig("data", "page", "next_cursor")
        refute_nil cursor
        KnowledgeGraph::Engine.new(vault_root: root).execute(KnowledgeGraph::UpdateEntity.new(entity_id: PERSON_ID, changes: { sensitivity: "restricted" }))
        assert_equal 404, request(app, "GET", "/api/v1/contacts/#{PERSON_ID}", cookie: cookie).status
        assert_equal 409, request(app, "GET", "/api/v1/contacts?limit=1&cursor=#{cursor}", cookie: cookie).status
        refute_includes request(app, "GET", "/api/v1/contacts", cookie: cookie).body, "Ada Example"
        # Policy configuration is process-scoped: restart discards old sessions.
        app.close
        denied_file = File.join(operator, "denied.json")
        File.write(denied_file, JSON.generate(version: 1, permissions: []), mode: "w", perm: 0o600)
        denied_settings = KnowledgeSDK::Dashboard::Settings.new(vault: root, timezone: "Europe/Berlin", secret_file: provision_secret(operator, secret),
          settings_file: denied_file, config_path: File.join(operator, "absent.yml"))
        denied = KnowledgeSDK::Dashboard::App.new(denied_settings, clock: -> { Time.utc(2026, 10, 25, 12) })
        assert_equal 401, request(denied, "GET", "/api/v1/contacts", cookie: cookie).status
        fresh, = login(denied, secret)
        routes.each do |route|
          response = request(denied, "GET", "/api/v1/#{route}", cookie: fresh)
          refute_includes response.body, "Ada Example"
          refute_includes response.body, HealthReadFixture::ANALYTE
        end
      ensure
        denied&.close
      end
    end
  end

  def test_p7_two_vault_instances_overlapping_ids_tokens_jobs_and_write_denial
    with_app do |first_root, first, first_secret, _settings, _advance|
      first_engine = create_base_entities(first_root)
      with_app do |second_root, second, second_secret, _settings2, _advance2|
        create_base_entities(second_root)
        first_engine.execute(KnowledgeGraph::RenameEntity.new(entity_id: PERSON_ID, new_name: "First synthetic tenant"))
        a, csrf = login(first, first_secret)
        b, = login(second, second_secret)
        assert_equal 401, request(second, "GET", "/api/v1/contacts", cookie: a).status
        assert_equal 401, request(first, "GET", "/api/v1/contacts", cookie: b).status
        assert_includes request(first, "GET", "/api/v1/contacts", cookie: a).body, "First synthetic tenant"
        refute_includes request(second, "GET", "/api/v1/contacts", cookie: b).body, "First synthetic tenant"
        assert_includes request(second, "GET", "/api/v1/contacts", cookie: b).body, "Ada Example"
        before = [first_root, second_root].map { |root| DashboardReadSnapshot.capture(root) }
        bridge = first.instance_variable_get(:@bridge)
        agent = first.instance_variable_get(:@sessions).fetch(a.split("=", 2).last)[:agent]
        allowed = bridge.gateway.discover(agent: agent)
        allowed.each do |contract|
          assert_includes KnowledgeSDK::Dashboard::Bridge::ALLOWED, contract["capability_id"]
          assert_equal "read_only", contract.dig("execution", "effects")
          assert_equal "none", contract.dig("policy", "approval")
        end
        bridge.gateway.registry.list.each do |manifest|
          next if KnowledgeSDK::Dashboard::Bridge::ALLOWED.include?(manifest.capability_id)
          assert_raises(KnowledgeSDK::Dashboard::HTTPError) { bridge.invoke(manifest.capability_id, {}, agent) }
          token = bridge.gateway.registry.reference(manifest).invocation_token
          decision = bridge.gateway.policy_check(invocation_token: token, arguments: {}, agent: agent)
          assert_equal false, decision.fetch(:allowed), manifest.capability_id
        end
        %w[kg.proposals.submit kg.proposals.approve kg.entities.create kg.capture.create kg.chat kg.extract].each do |id|
          assert_raises(KnowledgeSDK::Dashboard::HTTPError) { bridge.invoke(id, {}, agent) }
        end
        %w[execute approval proposals/submit capture finance/import chat extract automation/jobs/run].each do |path|
          assert_equal 404, request(first, "POST", "/api/v1/#{path}", cookie: a, csrf: csrf, body: {}).status
        end
        job = bridge.gateway.jobs.submit(agent_id: agent.id, capability_id: "synthetic.read") { { secret: "job secret" } }
        bridge.gateway.jobs.wait(job.id, agent_id: agent.id)
        assert_equal 404, request(second, "GET", "/api/v1/jobs/#{job.id}", cookie: b).status
        refute_includes request(first, "GET", "/api/v1/jobs/#{job.id}", cookie: a).body, "job secret"
        assert_equal before, [first_root, second_root].map { |root| DashboardReadSnapshot.capture(root) }
      end
    end
  end

  def test_p7_generic_storage_versions_and_configured_override_matrix
    [nil, 0, 1, 2, 3, 4].each do |version|
      with_app(schema: false) do |root, app, secret, settings, _advance|
        if version
          FileUtils.mkdir_p(File.dirname(settings.dataset_path))
          db = SQLite3::Database.new(settings.dataset_path)
          db.execute("PRAGMA user_version = #{version}")
          db.close
        end
        before = DashboardReadSnapshot.capture(root, database_path: settings.dataset_path)
        cookie, = login(app, secret)
        %w[dashboard/availability dashboard/overview search?q=synthetic finance/scopes health/labs?scopes=true automation/jobs notifications].each do |route|
          assert_equal 200, request(app, "GET", "/api/v1/#{route}", cookie: cookie).status
        end
        assert_equal before, DashboardReadSnapshot.capture(root, database_path: settings.dataset_path)
        refute File.exist?(File.join(root, ".knowledge")) unless version
      end
    end
    ["relative/rows.sqlite3", :external].each do |location|
      with_app do |root, _app, secret, settings, _advance|
        HealthReadFixture.build(root)
        with_vault do |operator|
          target = location == :external ? File.join(operator, "rows.sqlite3") : File.join(root, location)
          FileUtils.mkdir_p(File.dirname(target))
          # Online backup incorporates WAL; this is fixture setup, before browsing.
          original = SQLite3::Database.new(settings.dataset_path)
          dest = SQLite3::Database.new(target)
          backup = SQLite3::Backup.new(dest, "main", original, "main")
          backup.step(-1)
          backup.finish
          dest.execute("PRAGMA journal_mode = DELETE")
          dest.close
          original.close
          grants = File.join(operator, "settings.json")
          File.write(grants, JSON.generate(version: 1, permissions: GRANTS), mode: "w", perm: 0o600)
          override = KnowledgeSDK::Dashboard::Settings.new(vault: root, timezone: "Europe/Berlin", secret_file: provision_secret(operator, secret),
            dataset_path: location == :external ? target : location, settings_file: grants, config_path: File.join(operator, "absent.yml"))
          app = KnowledgeSDK::Dashboard::App.new(override, clock: -> { Time.utc(2026, 10, 25, 12) })
          before = DashboardReadSnapshot.capture(root, database_path: settings.dataset_path)
          logical = DashboardReadSnapshot.logical(target)
          cookie, = login(app, secret)
          response = request(app, "GET", "/api/v1/health/labs?subject_id=#{HealthReadFixture::SUBJECT}", cookie: cookie)
          assert_equal "ok", JSON.parse(response.body)["status"], response.body
          assert_equal logical, DashboardReadSnapshot.logical(target)
          assert_equal before, DashboardReadSnapshot.capture(root, database_path: settings.dataset_path)
        ensure
          app&.close
        end
      end
    end
  end
end
