# frozen_string_literal: true

require "tmpdir"
require "fiddle"
require_relative "validation_rss"
require_relative "../lib/knowledge_graph"

$stdout.sync = true
module RC4Timing
  def self.now
    Process.clock_gettime(Process::CLOCK_MONOTONIC)
  end

  def self.measure(label)
    start = now
    yield
  ensure
    row = Thread.current[:timings]
    row[label] = row.fetch(label, 0) + now - start if row
  end

  def self.trace(klass, name, label)
    klass.prepend(Module.new do
      define_method(name) do |*args, &block|
        RC4Timing.measure(label) { super(*args, &block) }
      end
      ruby2_keywords(name) if respond_to?(:ruby2_keywords, true)
    end)
  end


end

validator = KnowledgeGraph::ExternalValidator
RC4Timing.trace(validator::Candidate, :prepare, :prepare)
RC4Timing.trace(validator::Candidate, :verify!, :verify)
RC4Timing.trace(validator, :call, :validation)
RC4Timing.trace(KnowledgeGraph::Transaction, :commit, :commit)

Dir.mktmpdir("kg-rc4-") do |home|
  KnowledgeSDK.config_path = File.join(home, "config.yml")
  root = File.join(home, "vault")
  Dir.mkdir(root)
  Dir.mkdir(root + "/Notes")
  allowed = {}
  languages = ["северный сад", "mountain workshop", "παλιό λιμάνι"]
  sustained = ENV["KG_RC6_HOURS"] == "2"
  iterations = sustained || ENV["KG_RC5_LONG"] == "1" ? 240 : 100
  100_000.times do |i|
    path = "Notes/d#{i}.md"
    line = "#{languages[i % 3]} code#{i}"
    File.write(File.join(root, path), "---\nid: d#{i}\ntype: note\nsensitivity: normal\n---\n#{line}\n")
    allowed[path] = { id: "d#{i}".freeze, sensitivity: "normal", lines: [line.freeze].freeze }.freeze
  end

  snapshot = sustained || ENV["KG_RC6_SNAPSHOT"] == "1"
  allowed = KnowledgeSDK::SemanticIndex::GrantSnapshot.new(allowed) if snapshot
  # Rendezvous at the first access check, inside the actual shared StorageGate.
  enter, jobs, done = Queue.new, Queue.new, Queue.new
  grants = lambda do
    if Thread.current[:announce]
      Thread.current[:announce] = false
      enter << true
    end
    allowed
  end
  index = KnowledgeSDK::SemanticIndex.new(vault_root: root, directory: home, model: "axes-grams-v1",
    context: "rc4", policy: "normal", grants: grants)
  start = RC4Timing.now
  raise unless index.sync[:embedded] == 100_000
  puts JSON.generate(build: RC4Timing.now - start, notes: 100_000, immutable: snapshot, at: Time.now.to_f, peak: peak_mib, rss: ValidationMemory.rss)
  factory = KnowledgeSDK::FileJournal.new(directory: home, key: "t" * 32)
  engine = KnowledgeGraph::Engine.new(vault_root: root, transaction_factory: factory)
  engine.on(:before_execute) do |_context|
    row = Thread.current[:timings]
    row[:admission] = RC4Timing.now - row.fetch(:start) if row
  end

  reader = Thread.new do
    while (i = jobs.pop)
      Thread.current[:announce] = true
      t = RC4Timing.now
      result = index.retrieve(allowed.fetch("Notes/d#{i}.md")[:lines].first, mode: :hybrid)
      raise "wrong search result" unless result[:mode] == :hybrid && result[:hits].first[:id] == "d#{i}"
      done << RC4Timing.now - t
    end
  rescue StandardError => e
    enter << e
    done << e
    raise
  end

  blocked = 0
  engine.on(:before_commit) do |_context|
    next unless Thread.current[:timings]
    # A rejected request is not counted as a successful concurrent search.
    Thread.new do
      begin
        index.retrieve("mountain", mode: :hybrid)
        raise "dirty read"
      rescue KnowledgeSDK::StorageGate::Unavailable
        blocked += 1
      end
    end.value
  end
  rows = []
  sequence = 0
  started = RC4Timing.now
  begin
    iterations.times do |i|
      intent = KnowledgeGraph::CreateCapture.new(capture_id: "capture_" + i.to_s.rjust(26, "0"),
        kind: "idea", title: "Synthetic #{i}", body: "Synthetic body #{i}",
        source: "test", captured_at: "2026-08-06T12:00:00Z")
      jobs << ((12_347 * sequence + 21) % 100_000)
      sequence += 1
      signal = enter.pop
      raise signal unless signal == true
      row = Thread.current[:timings] = { start: RC4Timing.now }
      result = engine.execute(intent)
      row[:write] = RC4Timing.now - row.delete(:start)
      Thread.current[:timings] = nil
      raise "not a new write" if result.replayed
      elapsed = done.pop
      raise elapsed unless elapsed.is_a?(Numeric)
      row.merge!(at: Time.now.to_f, i: i, search: elapsed, peak: peak_mib, rss: ValidationMemory.rss, pages: GC.stat(:heap_allocated_pages), collections: GC.stat(:count), live: GC.stat(:heap_live_slots))
      if ENV["KG_RC4_SAMPLE_GC"] == "1" && ((i + 1) % 20).zero?
        # Diagnostic run only. Sample outside the measured operation.
        GC.start
        row.merge!(post_gc_live: GC.stat(:heap_live_slots), post_gc_rss: ValidationMemory.rss,
          post_gc_pages: GC.stat(:heap_allocated_pages))
      end
      row[:seq] = sequence
      row[:elapsed] = RC4Timing.now - started
      rows << row
      puts JSON.generate(row)
      next unless sustained

      while RC4Timing.now - started < (i + 1) * 30
        jobs << ((12_347 * sequence + 21) % 100_000)
        sequence += 1
        signal = enter.pop
        raise signal unless signal == true
        elapsed = done.pop
        raise elapsed unless elapsed.is_a?(Numeric)
        puts JSON.generate(seq: sequence, elapsed: RC4Timing.now - started,
          search: elapsed, rss: ValidationMemory.rss, peak: peak_mib,
          pages: GC.stat(:heap_allocated_pages), live: GC.stat(:heap_live_slots))
      end
    end
  ensure
    jobs << nil
    reader.value
  end
  duration = RC4Timing.now - started
  captures = KnowledgeCapture::Store.new(vault_root: root).all
  raise unless captures.size == iterations && captures.map(&:id).uniq.size == iterations && blocked == iterations
  raise unless Dir.children(root + "/Notes").size == 100_000
  raise unless engine.audit_log.events.count { |e| e["result"] == "success" } == iterations
  raise unless KnowledgeSDK::Runtime::Files.new(vault_root: root).each_receipt.count == iterations
  stats = %i[write search admission validation prepare verify commit].map do |k|
    values = rows.map { |r| r.fetch(k) }.sort
    [k, [values[iterations / 2 - 1], values[(iterations * 0.95).ceil - 1], values.last]]
  end.to_h
  GC.start
  puts JSON.generate(duration: duration, queries: sequence, writes: captures.size, blocked: blocked, timings: stats,
    rss_after_gc: ValidationMemory.rss, peak: peak_mib, live_after_gc: GC.stat(:heap_live_slots))
end
