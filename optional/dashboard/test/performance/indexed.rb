# frozen_string_literal: true

require_relative "matrix"
require "fiddle"
require_relative "../../../../test/validation_rss"
require "sqlite3"

# Run only against the synthetic profile created below. Never accept a Vault
# path to build, synchronize or repair. Counters do not retain SQL or names.
module DashboardCounters
  def initialize(*args, **kw, &block)
    super
    counts = Thread.current[:counts]
    return unless counts
    counts[:connections] += 1
    trace { |_sql| counts[:sql] += 1 }
  end
end
SQLite3::Database.prepend(DashboardCounters)
[[File, %i[open binread read stat lstat realpath size]], [Dir, %i[each_child glob]]].each do |klass, methods|
  klass.singleton_class.prepend(Module.new do
    methods.each do |name|
      define_method(name) do |*args, **kw, &block|
        counts = Thread.current[:counts]
        counts[:fs] += 1 if counts
        kw.empty? ? super(*args, &block) : super(*args, **kw, &block)
      end
    end
  end)
end

def read_page(app, cookie, route)
  Thread.current[:counts] = counts = Hash.new(0)
  start = Process.clock_gettime(Process::CLOCK_MONOTONIC)
  response = Rack::MockRequest.new(app).get("/api/v1/" + route, "HTTP_HOST" => "127.0.0.1:8765", "HTTP_COOKIE" => cookie)
  elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - start
  data = JSON.parse(response.body)
  items = data.dig("data", "items")
  valid = response.status == 200 && %w[ok partial].include?(data["status"]) && items && !items.empty?
  if valid && route.include?("top")
    valid = items.all? { |i| i.dig("interaction", "interaction_count").to_i.positive? }
  elsif valid
    capture = route.start_with?("captures")
    valid = items.length == 25 && items.all? do |item|
      n = item.fetch("id").split("_").last.to_i
      if capture
        item["title"] == "Synthetic capture #{n}" && n.between?(0, 9999)
      elsif item["id"] == HealthReadFixture::OTHER
        item["name"] == "Other synthetic patient"
      else
        item["name"] == "Synthetic contact #{n - 100_000}" && n.between?(100_000, 109_999)
      end
    end
  end
  raise "unusable #{route} #{response.status} #{data['status']} #{data.dig('error', 'code')} #{elapsed}" unless valid
  counts.merge(ms: (elapsed * 1000).round(2), rss: peak_mib, items: items.size, bytes: response.body.bytesize)
ensure
  Thread.current[:counts] = nil
end

def benchmark(home, rounds, concurrency)
  KnowledgeSDK.config_path = File.join(home, ENV["KG_STRESS_PROBE"] ? "probe/config.yml" : "config.yml")
  root = File.join(home, "vault")
  Dir.mktmpdir do |operator|
    secret = SecureRandom.urlsafe_base64(32)
    auth = File.join(operator, "auth")
    config = File.join(operator, "settings.json")
    File.write(auth, secret, mode: "w", perm: 0600)
    File.write(config, JSON.generate(version: 1, graph_reads: "indexed"), mode: "w", perm: 0600)
    settings = KnowledgeSDK::Dashboard::Settings.new(vault: root, timezone: "Europe/Berlin",
      secret_file: auth, settings_file: config, config_path: KnowledgeSDK.config_path)
    app = KnowledgeSDK::Dashboard::App.new(settings, clock: -> { DashboardPerformance::NOW })
    cookies = Array.new(concurrency) { DashboardPerformance.login(app, secret) }
    routes = %w[contacts?q=Synthetic&limit=25 captures?limit=25 contacts/top?as_of=2026-10-25]
    # Pace between request batches under the real 120/session and 240/global
    # minute windows. Leave measured HTTP time and all limits unchanged.
    batch = [120 / routes.size, 240 / (routes.size * concurrency)].min
    window = nil
    initial_rss = ValidationMemory.rss
    rounds.times do |round|
      if (round % batch).zero?
        sleep([61 - (Process.clock_gettime(Process::CLOCK_MONOTONIC) - window), 0].max) if window
        window = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      end
      routes.each do |route|
        workers = cookies.map { |cookie| Thread.new { read_page(app, cookie, route) } }
        workers.each do |w|
          puts JSON.generate(w.value.merge(route: route, concurrency: concurrency, round: round,
            at: Time.now.to_f, initial_rss: initial_rss, resident: ValidationMemory.rss))
        end
        STDOUT.flush
      end
      if ENV["KG_PROFILE_GC"] == "1"
        require "objspace"
        GC.start(full_mark: true, immediate_sweep: true)
        puts JSON.generate(round: round, live_slots: GC.stat(:heap_live_slots),
          live_mib: (ObjectSpace.memsize_of_all / 1048576.0).round(2), peak_mib: peak_mib)
      end
    end
  ensure
    app&.close
  end
end

if ENV["KG_STRESS_FIXTURE"]
  home = File.realpath(ENV.fetch("KG_STRESS_FIXTURE"))
  abort "synthetic directory required" unless %r{\A/(private/)?tmp/kg23stress\.[a-zA-Z0-9]+\z}.match?(home)
  benchmark(home, Integer(ARGV.fetch(0)), Integer(ARGV.fetch(1)))
else
  Dir.mktmpdir("kg23stress.") do |home|
    KnowledgeSDK.config_path = File.join(home, "config.yml")
    root = File.join(home, "vault")
    Dir.mkdir(root)
    DashboardPerformance.build(root, DashboardPerformance::PROFILES.fetch(ARGV.fetch(2, "stress")))
    KnowledgeSDK::GraphIndex.new(vault_root: root).build
    benchmark(home, Integer(ARGV.fetch(0)), Integer(ARGV.fetch(1)))
  end
end
