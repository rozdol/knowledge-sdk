# frozen_string_literal: true
# Copy this and read_snapshot.rb to a temporary directory, then run there using
# only installed gems. No source checkout path or existing Vault is accepted.
require "knowledge_sdk/dashboard"
require "tmpdir"
require "net/http"
require "socket"
require "timeout"
require_relative "read_snapshot"

raise "installed gems required" unless %w[knowledge-sdk knowledge-sdk-dashboard].all? { |name| Gem.loaded_specs[name] }
now = Time.utc(2026, 10, 25, 12)
Dir.mktmpdir("kg-dashboard-p7-installed-") do |operator|
  root = File.join(operator, "arbitrary-synthetic-vault")
  Dir.mkdir(root)
  KnowledgeSDK.config_path = File.join(operator, "absent.yml")
  KnowledgeSDK::PluginRegistry.new.install("personal-crm", root)
  graph = KnowledgeGraph::Engine.new(vault_root: root, clock: -> { now })
  subject = "person_00000000000000000000000011"
  graph.execute(KnowledgeGraph::CreateEntity.new(entity_type: "person", attributes: {
    id: subject, name: "Installed synthetic subject", tier: "active", sensitivity: "private", data_origin: "public"
  }))
  writer = StructuredDataset::Engine.new(vault_root: root, clock: -> { now })
  template = StructuredDataset.template_registry.fetch("blood_tests")
  writer.create("installed_samples", schema: template.definition.to_h, owner_id: subject,
    template_id: template.id, template_version: template.version, template_digest: template.digest)
  writer.insert("installed_samples", { test_date: "2026-10-25", observed_at: now.iso8601, analyte: "Synthetic assay", marker: "Synthetic assay", value: 12, unit: "mg/dL" })
  config = File.join(operator, "settings.json")
  indexed = ENV["KG_TEST_INDEXED"] == "1"
  if indexed
    graph.execute(KnowledgeGraph::CreateCapture.new(kind: "idea", title: "Installed Capture", body: "Synthetic body",
      source: "test", captured_at: now.iso8601))
    KnowledgeSDK::GraphIndex.new(vault_root: root).build
  end
  File.write(config, JSON.generate(version: 1, graph_reads: indexed ? "indexed" : "direct", permissions: %w[graph:read capture:read intelligence:read activity:read health:read dataset:read]), mode: "w", perm: 0o600)
  secret = SecureRandom.urlsafe_base64(32)
  secret_file = File.join(operator, "secret")
  File.write(secret_file, secret, mode: "w", perm: 0o600)
  reservation = TCPServer.new("127.0.0.1", 0)
  port = reservation.addr[1]
  reservation.close
  log = File.join(operator, "host.log")
  pid = Process.spawn(Gem.ruby, Gem.bin_path("knowledge-sdk", "kg"), "dashboard", "serve", "--vault", root,
    "--timezone", "Europe/Berlin", "--secret-file", secret_file, "--settings", config, "--port", port.to_s,
    "--config", KnowledgeSDK.config_path, out: log, err: log, chdir: operator)
  begin
    http = Net::HTTP.new("127.0.0.1", port, nil)
    http.read_timeout = 10
    pre = Timeout.timeout(15) do
      loop do
        begin
          break http.get("/api/v1/session")
        rescue Errno::ECONNREFUSED
          sleep 0.05
        end
      end
    end
    raise "session failed" unless pre.code == "200"
    csrf = JSON.parse(pre.body).fetch("csrf_token")
    origin = "http://127.0.0.1:#{port}"
    headers = { "Cookie" => pre["set-cookie"].split(";").first, "Origin" => origin, "X-CSRF-Token" => csrf, "Content-Type" => "application/json" }
    logged_in = http.post("/api/v1/session/login", JSON.generate(secret: secret), headers)
    raise "login failed" unless logged_in.code == "200"
    cookie = { "Cookie" => logged_in["set-cookie"].split(";").first }
    database = File.join(root, KnowledgeSDK::DATASET_PATH)
    before = DashboardReadSnapshot.capture(root, database_path: database)
    routes = ["/api/v1/search?q=Installed", "/api/v1/dashboard/availability", "/api/v1/dashboard/overview", "/api/v1/contacts", "/api/v1/captures", "/api/v1/activity",
      "/api/v1/health/labs?subject_id=#{subject}", "/api/v1/health/labs/series?subject_id=#{subject}&analyte=Synthetic+assay",
      "/api/v1/finance/scopes", "/api/v1/automation/jobs", "/api/v1/automation/schedules", "/api/v1/notifications"]
    routes.each do |route|
      response = http.get(route, cookie)
      raise "installed route failed: #{route}" unless response.code == "200" && response["cache-control"] == "no-store"
      if indexed && %w[/api/v1/contacts /api/v1/captures].include?(route)
        data = JSON.parse(response.body)
        raise "missing indexed data" unless data["status"] == "ok" && data.dig("data", "items").size == 1
      end
      raise "path/secret leak" if response.body.include?(root) || response.body.include?(secret)
    end
    assets = []
    %w[/ /contacts /agenda /finance /medical /memory /learning /search].each do |route|
      response = http.get(route)
      raise "missing shell" unless response.code == "200"
      assets.concat(response.body.scan(%r{(?:src|href)="(/assets/[^"]+)"}).flatten)
    end
    bodies = {}
    until assets.empty?
      path = assets.shift
      next if bodies.key?(path)
      response = http.get(path)
      raise "asset failed" unless response.code == "200"
      raise "asset hash failed" unless path.include?(Digest::SHA256.hexdigest(response.body)[0, 24])
      bodies[path] = response.body
      assets.concat(response.body.scan(%r{from "(/assets/[^"]+)"}).flatten)
    end
    bytes = bodies.values.sum(&:bytesize)
    raise "asset budget exceeded" unless bytes <= 250 * 1024
    raise "browsing mutated fixture" unless before == DashboardReadSnapshot.capture(root, database_path: database)
    puts JSON.generate(installed_versions: %w[knowledge-sdk knowledge-sdk-dashboard].to_h { |name| [name, Gem.loaded_specs.fetch(name).version.to_s] },
      routes: routes.length, hashed_assets: bodies.length, asset_bytes: bytes, logical_nonmutation: true, sqlite3: Gem.loaded_specs.fetch("sqlite3").version.to_s, ruby: RUBY_DESCRIPTION)
  ensure
    Process.kill("TERM", pid)
    Process.wait(pid)
  end
  raise "log secret leak" if File.read(log).include?(secret)
end
