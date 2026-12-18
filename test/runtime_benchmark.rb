# frozen_string_literal: true

require_relative "../lib/knowledge_graph"
require "sqlite3"
require "fiddle"
require "tmpdir"
require_relative "validation_rss"

Runtime = KnowledgeSDK::Runtime
def count_calls(klass, names)
  klass.prepend(Module.new do
    names.each do |name|
      define_method(name) do |*args, &block|
        Thread.current.thread_variable_get(:io)[:fs] += 1 if Thread.current.thread_variable_get(:io)
        super(*args, &block)
      end
      ruby2_keywords(name) if respond_to?(:ruby2_keywords, true)
    end
  end)
end
count_calls(File.singleton_class, %i[open read binread stat file? directory? symlink? exist? realpath lstat])
count_calls(File, %i[read stat each_line flock])
count_calls(Dir.singleton_class, %i[children each_child glob])
SQLite3::Database.prepend(Module.new do
  def initialize(*args)
    super
    trace { Thread.current.thread_variable_get(:io)[:sql] += 1 if Thread.current.thread_variable_get(:io) }
  end
  ruby2_keywords(:initialize) if respond_to?(:ruby2_keywords, true)
end)

def measure(root, mode, keys, workers)
  barrier = Queue.new
  ready = Queue.new
  samples = workers.times.map do
    Thread.new do
      files = Runtime.reader(root)
      sql = Runtime.const_get(:SQLite).new(files) if mode == :sql
      audit = KnowledgeGraph::AuditLog.new(vault_root: root, runtime: sql || files)
      store = KnowledgeGraph::ReceiptStore.new(vault_root: root, runtime: sql || files)
      ready << true
      barrier.pop
      Array.new(Integer(ENV.fetch("KG_BENCH_ROUNDS", "20"))) do
        counts = Thread.current.thread_variable_set(:io, Hash.new(0))
        start = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        if %i[find_files find_sql].include?(mode)
          raise unless audit.find("#{keys.first}-0").fetch("fingerprint") == keys.first
        elsif mode == :stream
          Runtime.with_snapshot(vault_root: root) do
            raise unless audit.each_event.count == keys.size * 3
            keys.first(20).each { |key| raise unless store.fetch(key).replayed }
          end
        elsif mode == :snapshot
          Runtime.with_snapshot(vault_root: root) do |reader|
            log = KnowledgeGraph::AuditLog.new(vault_root: root, runtime: reader)
            receipts = KnowledgeGraph::ReceiptStore.new(vault_root: root, runtime: reader)
            raise unless log.events.size == keys.size * 3
            keys.first(20).each { |key| raise unless receipts.fetch(key).replayed }
          end
        elsif mode == :compare
          result = Runtime.compare(vault_root: root)
          raise unless result.values_at("attempts", "receipts") == [keys.size * 3, keys.size]
        else
          raise unless audit.events.size == keys.size * 3
          keys.first(20).each { |key| raise unless store.fetch(key).replayed }
        end
        Thread.current.thread_variable_set(:io, nil)
        [(Process.clock_gettime(Process::CLOCK_MONOTONIC) - start) * 1000, counts[:fs], counts[:sql]]
      end
    ensure
      sql&.close
    end
  end
  workers.times { ready.pop }
  workers.times { barrier << true }
  ms, fs, sql = samples.flat_map(&:value).transpose
  ms.sort!
  puts JSON.generate(mode: mode, workers: workers, p50_ms: ms[ms.size / 2 - 1].round(2),
    p95_ms: ms[(ms.size * 0.95).ceil - 1].round(2), peak_mib: peak_mib,
    fs: fs.sum / ms.size, sql: sql.sum / ms.size)
end

Thread.abort_on_exception = true
Dir.mktmpdir do |home|
  KnowledgeSDK.config_path = File.join(home, "config.yml")
  root = File.join(home, "vault")
  Dir.mkdir(root)
  engine = KnowledgeGraph::Engine.new(vault_root: root)
  intent = KnowledgeGraph::CreateCapture.new(kind: "idea", title: "Тест", body: "Synthetic body",
    source: "test", captured_at: "2026-08-06T12:00:00Z")
  engine.execute(intent)
  key = KnowledgeGraph::ReceiptStore.new(vault_root: root).fingerprint(intent)
  payload = File.binread(File.join(root, Runtime::Files.receipt_path(key)))
  event = engine.audit_log.events.first
  keys = Array.new(500) { |i| Digest::SHA256.hexdigest(i.to_s) }
  File.open(engine.audit_log.path, "wb") do |file|
    keys.each do |fingerprint|
      File.binwrite(File.join(root, Runtime::Files.receipt_path(fingerprint)), payload.sub(key, fingerprint))
      3.times do |i|
        file.puts JSON.generate(event.merge("id" => "#{fingerprint}-#{i}", "fingerprint" => fingerprint, "replayed" => i > 0))
      end
    end
  end
  File.delete(File.join(root, Runtime::Files.receipt_path(key)))
  modes = ENV["KG_TEST_GROUP_A"] == "1" ? %i[files find_files persistent snapshot stream find_sql] : %i[files sql compare]
  modes.product([1, 4]).each do |mode, workers|
    if mode == :persistent && workers == 1
      migration = Runtime::Migration.new(vault_root: root)
      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      migration.prepare
      prepared = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      migration.activate(writers_stopped: true)
      activated = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      puts JSON.generate(prepare_ms: ((prepared - started) * 1000).round(2),
        switch_ms: ((activated - prepared) * 1000).round(2), bytes: Runtime::Authority.new(root).db.size)
    end
    pid = fork { measure(root, mode, keys, workers) }
    raise unless Process.wait2(pid).last.success?
  end
end
