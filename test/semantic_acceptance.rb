# frozen_string_literal: true

require "tmpdir"
require_relative "../lib/knowledge_graph"

raise "eager semantic model" if $LOADED_FEATURES.any? { |f| f.end_with?("/semantic/model.rb") }
Dir.mktmpdir do |dir|
  root = File.join(dir, "vault")
  Dir.mkdir(root)
  Dir.mkdir(File.join(root, "Captures"))
  grants = {}
  writer = KnowledgeGraph::YamlWriter.new
  hashes = {}
  1000.times do |i|
    id = format("capture_%026d", i)
    relative = "Captures/#{id}.md"
    path = File.join(root, relative)
    line = "ремонт авто #{i}"
    data = { "id" => id, "capture_id" => id, "type" => "capture", "title" => "hidden title",
             "status" => "inbox", "record_status" => "active", "created_by" => "test",
             "kind" => "thought", "review_state" => "unreviewed", "sensitivity" => "normal",
             "captured_at" => "2026-01-01T10:00:00Z", "evidence" => ["secret"] }
    File.write(path, writer.render(data, body: "#{line}\nскрытая строка\n"))
    hashes[path] = Digest::SHA256.file(path).hexdigest
    grants[relative] = { id: id, sensitivity: "normal", lines: [line] }
  end

  index = KnowledgeSDK::SemanticIndex.new(vault_root: root, directory: dir, grants: -> { grants },
    model: "axes-v1", policy: "test", context: "test")
  raise unless index.build[:embedded] == 1000
  raise unless index.sync[:embedded].zero?
  search = -> { index.search("fix car", limit: 1000).map { |hit| hit[:id] } }
  hybrid = lambda do
    result = index.retrieve("fix car", mode: :hybrid, limit: 1000)
    result[:hits].map { |hit| hit[:id] }
  end
  expected = grants.values.map { |g| g[:id] }
  raise unless search.call == expected && hybrid.call == expected
  raise unless hashes.all? { |path, hash| Digest::SHA256.file(path).hexdigest == hash }

  grants.keys.each_with_index do |relative, i|
    path = File.join(root, relative)
    case i % 4
    when 0 then File.unlink(path)
    when 1 then File.write(path, File.read(path).sub("normal", "restricted"))
    when 2 then grants.delete(relative)
    end
  end
  keep = expected.each_slice(4).map(&:last)
  raise unless hybrid.call == keep && search.call == keep
  raise unless index.sync[:embedded].zero?
  live = Dir.glob(File.join(dir, "*.vectors"))
  raise unless live.size == 1
  slot = JSON.parse(File.binread(live.first).split("\n", 2).last).fetch("slot")
  databases = Dir.glob(File.join(dir, "*.vectors.*.sqlite3"))
  raise unless databases == ["#{live.first}.#{slot}.sqlite3"]
  SQLite3::Database.new(databases.first, readonly: true) do |db|
    raise unless db.execute("SELECT id FROM chunks ORDER BY id").flatten == keep
  end

  grants.clear
  raise unless hybrid.call.empty? && search.call.empty? && Dir.glob(File.join(dir, "*.vectors*")).empty?
  puts "PASS 1000 Captures, 250 deleted, 250 restricted, 250 revoked, 250 retained, final 0"
end
