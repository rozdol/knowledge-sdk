# frozen_string_literal: true
# Offline, synthetic only. Takes a profile, never an existing Vault/storage path.
require "knowledge_sdk/dashboard"
require "rack/mock"
require "tmpdir"
require "json"
require "etc"
require_relative "../read_snapshot"
require_relative "fixture_batch"
require_relative "../browser/finance_fixture"
require_relative "../../../../test/agent_platform/health_fixture"

module DashboardPerformance
  NOW = Time.utc(2026, 10, 25, 12).freeze
  SEED = "dashboard-p0-v1".freeze
  PROFILES = {
    "smoke" => [10, 20, 10, 100, 100, 10],
    "budget" => [1000, 5000, 1000, 10_000, 10_000, 1000],
    "stress" => [10_000, 50_000, 10_000, 100_000, 100_000, 10_000]
  }.freeze

  def self.rss
    Integer(IO.popen(["ps", "-o", "rss=", "-p", Process.pid.to_s], &:read).strip) * 1024
  end

  def self.login(app, secret)
    mock = Rack::MockRequest.new(app)
    pre = mock.get("/api/v1/session", "HTTP_HOST" => "127.0.0.1:8765")
    response = mock.post("/api/v1/session/login", "HTTP_HOST" => "127.0.0.1:8765", "HTTP_ORIGIN" => "http://127.0.0.1:8765",
      "CONTENT_TYPE" => "application/json", "HTTP_COOKIE" => pre["set-cookie"].split(";").first,
      "HTTP_X_CSRF_TOKEN" => JSON.parse(pre.body).fetch("csrf_token"), input: JSON.generate(secret: secret))
    raise "synthetic login failed: #{response.status}" unless response.status == 200
    response["set-cookie"].split(";").first
  end

  def self.build(root, counts)
    people, relationships, captures, finance_rows, lab_rows, runtime = counts
    KnowledgeSDK::PluginRegistry.new.install("personal-crm", root)
    engine = KnowledgeGraph::Engine.new(vault_root: root, clock: -> { NOW })
    # Existing approved Finance workflow, including schema prerequisites.
    DashboardFinanceFixture.build(root, now: NOW)
    writer = StructuredDataset::Engine.new(vault_root: root, clock: -> { NOW })
    proposals = KnowledgeFinance::Proposals.new(vault_root: root, dataset_engine: writer, clock: -> { NOW })
    (finance_rows - 2).times.each_slice(10_000) do |indices|
      rows = indices.map do |index|
        { "operation" => "BUY", "effective_at" => NOW.iso8601, "quantity" => "0.1", "price" => "0.2", "fees" => "0",
          "owner_id" => DashboardFinanceFixture::OWNER, "account_id" => DashboardFinanceFixture::ACCOUNT, "asset_id" => DashboardFinanceFixture::ASSET,
          "currency" => "USD", "unit" => "share", "external_event_id" => "SYNTH-#{index}" }
      end
      proposal = proposals.rows(dataset: "finance_events", rows: rows, arguments: { "content" => "Synthetic performance batch #{indices.first}", "source_type" => "text", "origin_source" => SEED, "captured_at" => NOW.iso8601 })
      id = proposal.fetch("proposal_id")
      planned = proposals.store.load(id).fetch("planned_intents").map { |item| item.fetch("planned_intent_id") }
      proposals.store.approve(proposal_id: id, intent_ids: planned, actor_id: "synthetic-human")
      result = KnowledgeExtraction::ProposalSubmitter.new(engine: engine, store: proposals.store, dataset_engine: writer, clock: -> { NOW }).submit(id)
      raise "synthetic Finance setup refused" unless result["status"] == "executed"
      warn "fixture Finance #{indices.last + 3}/#{finance_rows}"
    end
    HealthReadFixture.build(root, today: NOW.to_date)
    # Existing Dataset API for synthetic row setup, outside the measured reader.
    # Nine mixed clinical rows and three qualitative rows already exist.
    (lab_rows - 12).times.each_slice(10_000) do |indices|
      writer.import_rows("clinical_samples", indices.map do |index|
        { test_date: NOW.to_date.iso8601, observed_at: NOW.iso8601, analyte: "Synthetic assay", marker: "Synthetic assay", panel: "Synthetic panel",
          value: index % 100, unit: "mg/dL", subject_id: HealthReadFixture::SUBJECT, sensitivity: "private", specimen: "serum", laboratory: "Synthetic laboratory" }
      end, source: SEED)
    end
    # Provision approved domain history before scaling graph files. This retains
    # exactly the same records/provenance while avoiding repeated validation of a
    # fully scaled graph during fixture setup; no measured reader uses a writer.
    stage_fixture(engine, people.times.map do |index|
      KnowledgeGraph::CreateEntity.new(entity_type: "person", attributes: {
        id: "person_#{(index + 100_000).to_s.rjust(26, '0')}", name: "Synthetic contact #{index}", aliases: [], tier: "active", sensitivity: "private", data_origin: "public"
      })
    end)
    warn "fixture contacts #{people}/#{people}"
    graph = KnowledgeGraph::GraphReader.new(vault_root: root)
    engine.execute(KnowledgeGraph::RecordInteraction.new(attributes: {
      name: "Synthetic recorded interaction", starts_at: NOW.iso8601,
      participants: [graph.find("person_#{100_000.to_s.rjust(26, '0')}").link, graph.find("person_#{100_001.to_s.rjust(26, '0')}").link],
      interaction_kind: "call", contact_weight: "substantive", sensitivity: "private", data_origin: "public"
    }))
    stage_fixture(engine, relationships.times.map do |index|
      KnowledgeGraph::AddRelationship.new(source: "person_#{(index % people + 100_000).to_s.rjust(26, '0')}", predicate: "knows",
        target: "person_#{(((index % people + 1 + index / people) % people) + 100_000).to_s.rjust(26, '0')}")
    end)
    warn "fixture relationships #{relationships}/#{relationships}"
    stage_fixture(engine, captures.times.map do |index|
      KnowledgeGraph::CreateCapture.new(capture_id: "capture_#{index.to_s.rjust(26, '0')}", kind: "note", title: "Synthetic capture #{index}",
        body: "Synthetic hostile text <script>neverExecute()</script>", captured_at: NOW.iso8601, language: "en", source: "synthetic")
    end)
    warn "fixture captures #{captures}/#{captures}"
    warn "fixture laboratory rows #{lab_rows}/#{lab_rows}"
    store = KnowledgeOrchestration::NotificationStore.new(vault_root: root, clock: -> { NOW })
    runtime.times { |index| store.create(kind: "info", title: "Synthetic #{index}", message: "Synthetic", source: SEED, trace_id: "synthetic", correlation_id: "synthetic-#{index}") }
    warn "fixture notifications #{runtime}/#{runtime}"
    counts
  end

  def self.cell(settings, secret, path, concurrency, threshold, stress: false)
    app = KnowledgeSDK::Dashboard::App.new(settings, clock: -> { NOW })
    cookies = Array.new(concurrency) { login(app, secret) }
    execute = lambda do |cookie|
      start = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      response = Rack::MockRequest.new(app).get(path, "HTTP_HOST" => "127.0.0.1:8765", "HTTP_COOKIE" => cookie)
      elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - start
      body = JSON.parse(response.body)
      { seconds: elapsed, http: response.status, status: body["status"], bytes: response.body.bytesize, limitations: Array(body.dig("completeness", "limitations")).map { |item| item.fetch("code") }, error: body.dig("error", "code"), data_present: !body["data"].nil? }
    rescue Exception => error
      raise unless error.is_a?(StandardError) || error.class.name == "Timeout::ExitException"
      { seconds: Process.clock_gettime(Process::CLOCK_MONOTONIC) - start, http: 0, status: "error", bytes: 0,
        limitations: [], error: error.class.name, data_present: false }
    end
    # Warm the declared concurrency, including its normal heap/thread footprint.
    # Five rounds mean five requests per worker, not five sequential requests
    # followed by the first-ever concurrent allocation burst in measured RSS.
    cookies.map { |cookie| Thread.new { 5.times { execute.call(cookie) } } }.each(&:value)
    GC.start
    before = rss
    queue = Queue.new
    30.times { |index| queue << index }
    samples = Array.new(30)
    workers = cookies.map do |cookie|
      Thread.new do
        loop do
          index = queue.pop(true) rescue break
          samples[index] = execute.call(cookie)
        end
      end
    end
    workers.each(&:value)
    growth = [rss - before, 0].max
    seconds = samples.map { |sample| sample.fetch(:seconds) }.sort
    refusal_codes = %w[source_bound_reached finance_replay_bound_reached laboratory_source_bound_reached runtime_source_bound_reached]
    passed = samples.all? do |sample|
      usable = %w[ok empty partial].include?(sample[:status]) && sample[:data_present]
      bounded = stress && sample[:status] == "unavailable" && !sample[:data_present] && !(sample[:limitations] & refusal_codes).empty?
      sample[:http] == 200 && (usable || bounded) && sample[:bytes] <= 1_048_576
    end &&
      seconds[28] <= threshold && growth <= 128 * 1024 * 1024
    { route: path, concurrency: concurrency, warmups: 5, warmup_requests: 5 * concurrency, samples: samples, median_seconds: (seconds[14] + seconds[15]) / 2,
      p95_seconds: seconds[28], max_seconds: seconds.last, rss_growth_bytes: growth, p95_budget_seconds: threshold, passed: passed }
  ensure
    app&.close
  end

  def self.run(profile)
    counts = PROFILES.fetch(profile)
    report = { profile: profile, seed: SEED, now: NOW.iso8601, ruby: RUBY_DESCRIPTION, platform: RUBY_PLATFORM,
      cpu_count: Etc.nprocessors, measurement: "in-process Rack HTTP/Gateway, warm filesystem, no report cache", fixture_counts: counts,
      count_order: %w[contacts relationships captures finance_events laboratory_rows notifications], cells: [],
      browser_timings_measured: false, latest_stable_ruby_verified: false,
      nonmutation_proof: "all file hashes and complete schema/table-row logical SHA256 (verification rows released before timing)" }
    Dir.mktmpdir("kg-dashboard-p7-performance-") do |operator|
      KnowledgeSDK.config_path = File.join(operator, "absent.yml")
      root = File.join(operator, "arbitrary-synthetic-vault")
      Dir.mkdir(root)
      build(root, counts)
      secret = SecureRandom.urlsafe_base64(32)
      secret_file = File.join(operator, "secret")
      File.write(secret_file, secret, mode: "w", perm: 0o600)
      config = File.join(operator, "settings.json")
      File.write(config, JSON.generate(version: 1, permissions: %w[graph:read capture:read intelligence:read activity:read finance:read dataset:read health:read notification:read]), mode: "w", perm: 0o600)
      settings = KnowledgeSDK::Dashboard::Settings.new(vault: root, timezone: "Europe/Berlin", secret_file: secret_file, settings_file: config, config_path: KnowledgeSDK.config_path)
      inputs = Dir.glob(File.join(root, "**/*.md")) + Dir.glob(File.join(root, KnowledgeSDK::RUNTIME_PATH, "**/*.{json,jsonl}"))
      report[:source_budget] = { files: inputs.length, bytes: inputs.sum { |path| File.size(path) }, max_files: 50_000, max_bytes: 32 * 1024 * 1024 }
      before = DashboardReadSnapshot.capture(root, database_path: settings.dataset_path, digest_database: true)
      cases = { "/api/v1/contacts?q=Synthetic&limit=25" => 1, "/api/v1/contacts/top?as_of=2026-10-25" => 2,
        "/api/v1/captures?limit=25" => 1, "/api/v1/notifications?limit=25" => 1,
        "/api/v1/finance/positions?owner_id=#{DashboardFinanceFixture::OWNER}&as_of=2026-10-25" => 5,
        "/api/v1/health/labs/series?subject_id=#{HealthReadFixture::SUBJECT}&analyte=Synthetic+assay" => 5 }
      cases.each do |path, threshold|
        [1, 4].each do |concurrency|
          cell = cell(settings, secret, path, concurrency, profile == "stress" ? 30 : threshold, stress: profile == "stress")
          report[:cells] << cell
          warn JSON.generate(cell.reject { |key, _| key == :samples })
        end
      end
      after = DashboardReadSnapshot.capture(root, database_path: settings.dataset_path, digest_database: true)
      report[:nonmutation] = before == after
      report[:nonmutation_differences] = {
        files_added: after["files"].keys - before["files"].keys, files_removed: before["files"].keys - after["files"].keys,
        files_changed: before["files"].keys.select { |path| after["files"].key?(path) && before["files"][path] != after["files"][path] },
        directories_added: after["directories"] - before["directories"], directories_removed: before["directories"] - after["directories"],
        logical_database_changed: before["database"] != after["database"]
      }
      report[:passed] = report[:nonmutation] && report[:cells].all? { |cell| cell[:passed] }
      report[:release_gate] = profile == "smoke" ? "smoke_only" : "browser_and_runtime_matrix_still_required"
    end
    puts JSON.pretty_generate(report)
    report[:passed]
  end
end

if $PROGRAM_NAME == __FILE__
  profile = ARGV.fetch(0, "budget")
  abort "usage: ruby matrix.rb [smoke|budget|stress] (no existing Vault accepted)" unless ARGV.length <= 1 && DashboardPerformance::PROFILES.key?(profile)
  exit(DashboardPerformance.run(profile) ? 0 : 1)
end
