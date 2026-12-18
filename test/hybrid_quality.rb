# frozen_string_literal: true

require "tmpdir"
require "fiddle"
require_relative "validation_rss"
require_relative "../lib/knowledge_graph"

require_relative "rc_reference" if ARGV[1] == "reference"
corpus = ARGV[1] ? "rc_corpus.tsv" : "hybrid_corpus.tsv"
rows = File.readlines(File.join(__dir__, corpus), chomp: true).map { |s| s.split("\t") }
raise unless rows.group_by { |row| row.first(2) }.values.map(&:size) == [3] * 12

Dir.mktmpdir do |dir|
  root = File.join(dir, "vault")
  Dir.mkdir(root)
  Dir.mkdir(root + "/Notes")
  allowed = {}
  rows.flat_map { |row| row.last(2) }.each_with_index do |line, i|
    id = format("doc%03d", i)
    path = "Notes/#{id}.md"
    File.write(File.join(root, path), "---\nid: #{id}\ntype: note\nsensitivity: normal\n---\n#{line}\n")
    allowed[path] = { id: id, sensitivity: "normal", lines: [line] }
  end
  mode = ARGV.fetch(0).to_sym
  model = "axes-grams-v1" unless mode == :lexical
  index = KnowledgeSDK::SemanticIndex.new(vault_root: root, directory: dir, model: model,
    context: "bench", policy: "v1", grants: -> { allowed })
  raise unless !model || index.sync[:chunks] == rows.size * 2
  search = lambda do |query|
    next index.search(query) if mode == :semantic

    result = index.retrieve(query, mode: mode)
    raise unless result[:mode] == mode

    result[:hits]
  end
  2.times { search.call("warmup") }
  samples = []
  ranks = rows.each_with_index.map do |(_, _, query, _, _), i|
    start = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    ids = search.call(query).map { |hit| hit[:id] }
    samples << (Process.clock_gettime(Process::CLOCK_MONOTONIC) - start) * 1000
    raise unless ids.uniq == ids

    rank = ids.index(format("doc%03d", 2 * i))
    rank && rank + 1
  end
  samples.sort!
  puts JSON.generate(mode: mode, ranks: ranks, p50: samples[17].round(2), p95: samples[34].round(2),
    rss: peak_mib, bytes: Dir.glob(dir + "/*.vectors*").sum { |file| File.size(file) })
end
