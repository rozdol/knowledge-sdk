# frozen_string_literal: true

require "tmpdir"
require "fiddle"
require_relative "validation_rss"
require_relative "../lib/knowledge_graph"

size = Integer(ARGV.fetch(0))
raise unless [10_000, 50_000, 100_000].include?(size)
$stdout.sync = true
def now
  Process.clock_gettime(Process::CLOCK_MONOTONIC)
end

Dir.mktmpdir do |dir|
  root = File.join(dir, "vault")
  Dir.mkdir(root)
  Dir.mkdir(root + "/Notes")
  allowed = {}
  languages = ["северный сад", "mountain workshop", "παλιό λιμάνι"]
  size.times do |i|
    path = "Notes/d#{i}.md"
    line = "#{languages[i % 3]} code#{i}"
    File.write(File.join(root, path), "---\nid: d#{i}\ntype: note\nsensitivity: normal\n---\n#{line}\n")
    allowed[path] = { id: "d#{i}", sensitivity: "normal", lines: [line] }
  end
  index = KnowledgeSDK::SemanticIndex.new(vault_root: root, directory: dir, model: "axes-grams-v1",
    context: "rc", policy: "normal", grants: -> { allowed })
  start = now
  raise unless index.sync[:embedded] == size
  build = now - start
  bytes = Dir.glob(dir + "/*.vectors*").sum { |file| File.size(file) }
  puts JSON.generate(n: size, build: build, peak: peak_mib, bytes: bytes)
  ids = [0, 1, 2, size / 3, size / 2, size - 3, size - 2, size - 1]
  ids.concat(Array.new(22) { |i| (12347 * i + 21) % size }) if ARGV[1] == "--full"
  samples = ids.map do |i|
    t = now
    result = index.retrieve(allowed.fetch("Notes/d#{i}.md")[:lines].first, mode: :hybrid)
    elapsed = now - t
    raise unless result[:mode] == :hybrid && result[:hits].first[:id] == "d#{i}"
    puts JSON.generate(n: size, seconds: elapsed, rss: peak_mib)
    elapsed
  end.sort
  puts JSON.generate(n: size, samples: ids.size, p50: samples[(ids.size - 1) / 2], p95: samples[(ids.size * 0.95).ceil - 1], max: samples.last, rss: peak_mib)
end
