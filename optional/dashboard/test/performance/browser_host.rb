# frozen_string_literal: true
require_relative "matrix"
require "socket"
operator = File.realpath(ARGV.fetch(0))
profile = ARGV.fetch(1)
raise "unsupported synthetic browser profile" unless %w[smoke budget].include?(profile)
KnowledgeSDK.config_path = File.join(operator, "absent.yml")
vault = File.join(operator, "synthetic-performance-vault")
Dir.mkdir(vault)
DashboardPerformance.build(vault, DashboardPerformance::PROFILES.fetch(profile))
secret = SecureRandom.urlsafe_base64(32)
secret_file = File.join(operator, "secret")
File.write(secret_file, secret, mode: "w", perm: 0o600)
config = File.join(operator, "settings.json")
File.write(config, JSON.generate(version: 1, permissions: %w[graph:read capture:read intelligence:read activity:read dataset:read finance:read health:read notification:read]), mode: "w", perm: 0o600)
reservation = TCPServer.new("127.0.0.1", 0)
port = reservation.addr[1]
reservation.close
settings = KnowledgeSDK::Dashboard::Settings.new(vault: vault, timezone: "Europe/Berlin", port: port, secret_file: secret_file, settings_file: config, config_path: KnowledgeSDK.config_path)
app = KnowledgeSDK::Dashboard::App.new(settings, clock: -> { DashboardPerformance::NOW })
log = File.open(File.join(operator, "host.log"), "w")
metadata = { origin: settings.origin, secret: secret, vault: vault, ruby: RUBY_DESCRIPTION,
  files: Dir.glob(File.join(vault, "**/*"), File::FNM_DOTMATCH).select { |path| File.file?(path) && !path.start_with?(settings.dataset_path) }.to_h { |path| [path, Digest::SHA256.file(path).hexdigest] },
  logical: DashboardReadSnapshot.logical_digest(settings.dataset_path) }
server = KnowledgeSDK::Dashboard::Server.new(app, BindAddress: "127.0.0.1", Port: port,
  StartCallback: -> { File.write(File.join(operator, "fixture.json"), JSON.generate(metadata), mode: "w", perm: 0o600) },
  AccessLog: [], Logger: WEBrick::Log.new(log, WEBrick::Log::FATAL))
%w[INT TERM].each { |signal| Signal.trap(signal) { server.shutdown } }
server.start
app.close
File.write(File.join(operator, "logical-after.json"), JSON.generate(DashboardReadSnapshot.logical_digest(settings.dataset_path)))
log.close
