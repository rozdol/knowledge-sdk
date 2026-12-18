# frozen_string_literal: true

require "open3"
require "tmpdir"
require "json"
require "fiddle"
require_relative "validation_rss"

unless ARGV.first == "--worker"
  %w[v18 copy auto journal].each do |mode|
    sdk = mode == "v18" ? ENV.fetch("KG_BASELINE") : File.expand_path("..", __dir__)
    out, err, status = Open3.capture3({"KG_VALIDATION_COPY" => mode},
      RbConfig.ruby, "-I#{sdk}/lib", __FILE__, "--worker", mode)
    abort err unless status.success?
    puts out
    STDOUT.flush
  end
  exit
end

require "knowledge_graph"

def now
  Process.clock_gettime(Process::CLOCK_MONOTONIC)
end

def measure_phase(name)
  start = now
  result = yield
  $sample[name] += (now - start) * 1000
  result
end

def time_method(klass, method, label)
  klass.prepend(Module.new do
    define_method(method) do |*args, &block|
      measure_phase(label) { super(*args, &block) }
    end
  end)
end

def write_capture(engine, i)
  engine.execute(KnowledgeGraph::CreateCapture.new(
    capture_id: "capture_" + i.to_s.rjust(26, "0"), kind: "idea", title: "Test",
    body: "Synthetic body", source: "test", captured_at: "2026-08-06T12:00:00Z"
  ))
end

Dir.mktmpdir do |home|
  KnowledgeSDK.config_path = File.join(home, "config.yml")
  root = Pathname.new(home).realpath.join("synthetic")
  folder = root.join("Captures")
  folder.mkpath
  journal = ARGV.last == "journal"
  if journal
    directory = File.join(home, "journal")
    Dir.mkdir(directory, 0700)
    factory = KnowledgeSDK::FileJournal.new(directory: directory, key: "t" * 32)
  end
  engine = KnowledgeGraph::Engine.new(vault_root: root, transaction_factory: factory)
  write_capture(engine, 0)
  seed = "capture_" + "0" * 26
  content = folder.join("#{seed}.md").read
  1.upto(299) do |i|
    id = "capture_" + i.to_s.rjust(26, "0")
    folder.join("#{id}.md").write(content.gsub(seed, id))
  end

  validator = KnowledgeGraph::ExternalValidator
  if ARGV.last == "v18"
    time_method(validator, :copy_validation_surface, :prepare_ms)
    time_method(FileUtils.singleton_class, :copy_file, :copy_ms)
  else
    candidate = validator::Candidate
    time_method(candidate, :prepare, :prepare_ms)
    time_method(candidate, :inventory, :walk_ms)
    time_method(candidate, :verify!, :verify_ms)
    time_method(candidate, :copy, :copy_ms)
    candidate.prepend(Module.new do
      def clone_file(*args)
        super.tap { |ok| $sample[:clones] += 1 if ok }
      end
    end)
  end
  time_method(KnowledgeGraph::Transaction, :commit, :commit_ms)
  time_method(KnowledgeGraph::Transaction, :materialize_to, :overlay_ms)
  probe = File.join(home, "metrics")
  Open3.singleton_class.prepend(Module.new do
    define_method(:capture3) do |env, *cmd|
      reader = Thread.new do
        measure_phase(journal ? :unavailable_ms : :read_ms) do
          if journal
            begin
              KnowledgeSDK::StorageGate.read(root) { raise "reader entered pending transaction" }
            rescue KnowledgeSDK::StorageGate::Unavailable
              next
            end
          end
          count = KnowledgeCapture::Store.new(vault_root: root).all.size
          raise "incomplete" unless count == $expected
        end
      end
      env = env.merge("RUBYOPT" => "-r#{File.expand_path('validation_probe.rb', __dir__)}",
                      "KG_PROBE_FILE" => probe, "KG_SHADOW_PARSE" => ($expected == 320 ? "1" : nil), "KG_START" => now.to_s)
      result = measure_phase(:validator_ms) { super(env, *cmd) }
      reader.value
      $sample.merge!(JSON.parse(File.read(probe), symbolize_names: true))
      result
    end
  end)

  calls = %i[open read binread write binwrite lstat stat file? directory? mkdir copy_stream fsync rename unlink glob each_child]
  trace = TracePoint.new(:c_call) do |event|
    if calls.include?(event.method_id) && [File, IO, Dir].any? { |c| event.self == c || event.self.is_a?(c) }
      $sample[:fs] += 1
    end
  end
  samples = 21.times.map do |i|
    $sample = Hash.new(0)
    $expected = 300 + i
    trace.enable if i == 20
    measure_phase(:write_ms) { write_capture(engine, 10000 + i) }
    trace.disable
    if journal
      measure_phase(:retry_ms) do
        KnowledgeSDK::StorageGate.read(root) do
          raise "missing committed capture" unless KnowledgeCapture::Store.new(vault_root: root).all.size == $expected + 1
        end
      end
    end
    if ARGV.last == "v18"
      $sample[:walk_ms] = $sample[:prepare_ms] - $sample[:copy_ms]
      $sample[:prepare_ms] += $sample[:overlay_ms]
    else
      $sample[:walk_ms] -= $sample[:verify_ms]
    end
    $sample[:outside_validator_ms] = $sample[:write_ms] - $sample[:validator_ms]
    $sample
  end
  traced = samples.pop
  if ENV["KG_TIMING_SAMPLES"] == "1"
    puts JSON.generate(samples)
    exit
  end
  stats = samples.first.keys.map do |key|
    sorted = samples.map { |s| s.fetch(key) }.sort
    [key, [sorted[9].round(2), sorted[18].round(2)]]
  end.to_h
  puts JSON.generate(stats.merge(mode: ARGV.last, parent_mib: peak_mib, fs: traced[:fs] + traced[:clones], duplicates: traced[:duplicates], shadow_calls: traced[:parses]))
end
