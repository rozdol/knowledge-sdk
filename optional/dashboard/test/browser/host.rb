# frozen_string_literal: true

# Synthetic test fixture only. No test controls or clock hooks enter the product.
require "knowledge_sdk/dashboard"
require "socket"
require_relative "../read_snapshot"
if ENV["DASHBOARD_INSTALLED_SMOKE"] == "1"
  raise "installed product gems required" unless %w[knowledge-sdk knowledge-sdk-dashboard].all? { |name| Gem.loaded_specs[name] }
end
operator = File.realpath(ARGV.fetch(0))
KnowledgeSDK.config_path = File.join(operator, "sdk-config.yml")
vault = File.join(operator, "synthetic-independent-vault")
Dir.mkdir(vault)
KnowledgeSDK::PluginRegistry.new.install("personal-crm", vault)
engine = KnowledgeGraph::Engine.new(vault_root: vault, run_id: "run_00000000000000000000000001")
[
  ["person_00000000000000000000000002", (ARGV.include?("--tenant-second") ? "Second tenant synthetic" : "Ada Synthetic"), ["Ada", "Αδά", "Ада"], "private"],
  ["person_00000000000000000000000003", "Synthetic <img src=x onerror=window.injected=true>", ["Unsafe"], "private"],
  ["person_00000000000000000000000004", "Hidden Synthetic", ["Secret"], "restricted"],
  ["person_00000000000000000000000005", "Other Synthetic", [], "private"]
].each do |id, name, aliases, sensitivity|
  engine.execute(KnowledgeGraph::CreateEntity.new(entity_type: "person", attributes: {
    id: id, name: name, aliases: aliases, tier: "active", sensitivity: sensitivity, data_origin: "public"
  }))
end
reader = KnowledgeGraph::GraphReader.new(vault_root: vault)
engine.execute(KnowledgeGraph::RecordInteraction.new(attributes: {
  name: "Synthetic recorded call", starts_at: Time.now.getutc.iso8601,
  participants: [reader.find("person_00000000000000000000000002").link, reader.find("person_00000000000000000000000005").link],
  interaction_kind: "call", contact_weight: "substantive", sensitivity: "private", data_origin: "public"
}))
engine.execute(KnowledgeGraph::AddRelationship.new(source: "person_00000000000000000000000002", predicate: "knows", target: "person_00000000000000000000000005"))
engine.execute(KnowledgeGraph::CreateCapture.new(capture_id: "capture_00000000000000000000000006", kind: "bookmark", title: "Synthetic research resource",
  body: "**Synthetic** research on Unicode Αδά and literal text <script>neverExecute()</script>.",
  captured_at: Time.now.getutc.iso8601, language: "en", source: "test"))
finance = ARGV.include?("--finance")
health = ARGV.include?("--health")
operations = ARGV.include?("--operations")
require_relative "../../../../test/agent_platform/operational_fixture" if operations
schedule_config = OperationalFixture.build(vault, operator) if operations
require_relative "../../../../test/agent_platform/health_fixture" if health
HealthReadFixture.build(vault, today: Time.now.utc.to_date) if health
require_relative "finance_fixture" if finance
DashboardFinanceFixture.build(vault) if finance
settings_file = File.join(operator, "settings.json")
settings_values = { version: 1, permissions: %w[graph:read capture:read intelligence:read activity:read] + (finance ? %w[finance:read dataset:read] : []) + (health ? %w[health:read dataset:read] : []) + (operations ? %w[orchestration:read notification:read] : []) }
settings_values.merge!(schedule_config: schedule_config, execution_timezone: "Europe/Berlin") if operations
if ENV["KG_TEST_INDEXED"] == "1"
  KnowledgeSDK::GraphIndex.new(vault_root: vault).build
  settings_values[:graph_reads] = "indexed"
end
File.write(settings_file, JSON.generate(settings_values), mode: "w", perm: 0o600)
secret = SecureRandom.urlsafe_base64(32)
secret_file = File.join(operator, "secret")
File.write(secret_file, secret, mode: "w", perm: 0o600)
reservation = TCPServer.new("127.0.0.1", 0)
port = reservation.addr[1]
reservation.close
settings = KnowledgeSDK::Dashboard::Settings.new(vault: vault, timezone: "Europe/Berlin",
  secret_file: secret_file, settings_file: settings_file, config_path: KnowledgeSDK.config_path, port: port)
clock_file = File.join(operator, "clock-shift")
File.write(clock_file, "0")
clock = -> { Time.now + Integer(File.read(clock_file)) }
log = File.open(File.join(operator, "host.log"), "w")
app = KnowledgeSDK::Dashboard::App.new(settings, clock: clock, logger: log)
metadata = { origin: settings.origin, secret: secret, vault: vault,
             files: Dir.glob(File.join(vault, "**", "*"), File::FNM_DOTMATCH).select { |path| File.file?(path) && (!(finance || health) || !path.start_with?(settings.dataset_path)) }.to_h { |path| [path, Digest::SHA256.file(path).hexdigest] } }
metadata[:logical] = DashboardReadSnapshot.logical(settings.dataset_path) if finance || health
server = KnowledgeSDK::Dashboard::Server.new(app, BindAddress: "127.0.0.1", Port: port,
  StartCallback: -> { File.write(File.join(operator, "fixture.json"), JSON.generate(metadata), mode: "w", perm: 0o600) },
  RequestTimeout: 10, AccessLog: [], Logger: WEBrick::Log.new(File::NULL, WEBrick::Log::FATAL))
%w[INT TERM].each { |signal| Signal.trap(signal) { server.shutdown } }
server.start
app.close
File.write(File.join(operator, "logical-after.json"), JSON.generate(DashboardReadSnapshot.logical(settings.dataset_path))) if finance || health
log.close
