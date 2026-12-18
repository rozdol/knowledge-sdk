# frozen_string_literal: true

require "tmpdir"
require "fiddle"
require_relative "validation_rss"
require_relative "../lib/knowledge_graph"

# Each pair identifies one relevant document. No model or corpus download.
pairs = [
  ["починить авто", "fix vehicle"], ["purchase flat", "купить квартиру"],
  ["снять дом", "lease apartment"], ["plane tickets", "билеты самолет"],
  ["щенок", "puppy"], ["kitten", "кошка"], ["программирование", "coding"],
  ["job interview", "собеседование работа"], ["восстановить бэкап", "recover backup"],
  ["music guitar", "песня гитара"], ["уроки испанского", "Spanish classes"],
  ["doctor appointment", "запись к врачу"], ["Павел Орлов", "Орлов"],
  ["Cobalt workshop", "Cobalt"], ["Лимассол", "Лимасол"], ["Snowboarding", "snowboard"]
]
name, size = ARGV.fetch(0), Integer(ARGV.fetch(1))
mode = ARGV.fetch(2, "semantic").to_sym
Dir.mktmpdir do |dir|
  root = File.join(dir, "vault")
  Dir.mkdir(root)
  Dir.mkdir(root + "/Notes")
  allowed = {}
  add = lambda do |i, line|
    path = "Notes/d#{i}.md"
    File.write(File.join(root, path), "---\nid: d#{i}\ntype: note\nsensitivity: normal\n---\n#{line}\n")
    allowed[path] = { id: "d#{i}", sensitivity: "normal", lines: [line] }
  end
  size.times { |i| add.call(i, pairs[i] ? pairs[i][0] : "project document #{i}") }
  index = KnowledgeSDK::SemanticIndex.new(vault_root: root, directory: dir, model: mode == :lexical ? nil : name,
    context: "bench", policy: "v1", grants: -> { allowed })
  now = -> { Process.clock_gettime(Process::CLOCK_MONOTONIC) }
  build = update = single_ms = 0.0
  bytes = 0
  unless mode == :lexical
    start = now.call
    raise unless index.sync[:embedded] == size
    build = now.call - start
    bytes = Dir.glob(dir + "/*.vectors*").sum { |file| File.size(file) }
    add.call(size - 1, "new project")
    model = index.instance_variable_get(:@model)
    encode = model.method(:encode)
    encode_ms = 0.0
    model.define_singleton_method(:encode) do |line|
      stamp = now.call
      encode.call(line).tap { encode_ms += (now.call - stamp) * 1000 }
    end
    start = now.call
    raise unless index.sync[:embedded] == 1
    update = now.call - start
    single_ms = encode_ms
  end
  add.call(size - 1, "new project") if mode == :lexical
  search = lambda do |query|
    next index.search(query) if mode == :semantic

    result = index.retrieve(query, mode: mode)
    raise unless result.fetch(:mode) == mode

    result.fetch(:hits)
  end
  2.times { search.call("warmup") }
  first = top = 0
  samples = (pairs * 2).each_with_index.map do |(_, query), i|
    start = now.call
    ids = search.call(query).map { |hit| hit[:id] }
    elapsed = now.call - start
    if i < pairs.size
      first += 1 if ids.first == "d#{i}"
      top += 1 if ids.include?("d#{i}")
    end
    elapsed * 1000
  end.sort
  puts JSON.generate(mode: mode, model: mode == :lexical ? nil : name, n: size, build_s: build.round(3), per_second: build.positive? ? (size / build).round : nil,
    bytes: bytes, single_ms: single_ms.round(3), update_ms: (1000 * update).round(1), peak_mib: peak_mib,
    p50: samples[15].round(1), p95: samples[30].round(1), top1: first, top10: top, total: pairs.size)
end
