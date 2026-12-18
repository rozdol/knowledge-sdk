# frozen_string_literal: true

# Compare an immutable, generated acceptance corpus with the original v18 gem sources.
require_relative "../lib/knowledge_graph"
require "open3"
require "tmpdir"

program = DATA.read
baseline = File.realpath(ENV.fetch("KG_BASELINE"))
root = Pathname.new(ARGV.fetch(0)).realpath
abort "expected synthetic acceptance root" unless %r{\A/(private/)?tmp/pkg-acceptance-run_[0-9A-Z]{26}\z}.match?(root.to_s)
Dir.mktmpdir do |home|
  KnowledgeSDK.config_path = File.join(home, "config.yml")
  index = KnowledgeSDK::GraphIndex.new(vault_root: root)
  index.build
  expected = nil
  %w[v18 legacy shadow indexed].each do |mode|
    switches = KnowledgeSDK::IndexReads::SCENARIOS.map { |name| [name, mode] }.to_h
    switches["dataset_db"] = KnowledgeSDK.dataset_path(root).to_s
    File.write(KnowledgeSDK.config_path, YAML.dump("version" => 1, "graph_reads" => { root.to_s => switches }))
    sdk = mode == "v18" ? baseline : File.expand_path("..", __dir__)
    out, err, status = Open3.capture3({ "KG_CONFIG" => KnowledgeSDK.config_path, "KG_DATASET_DB" => nil, "KG_VAULT" => nil },
      RbConfig.ruby, "-I#{sdk}/lib", "-e", program, root.to_s)
    raise err unless status.success?
    result = JSON.parse(out)
    expected ||= result.fetch("digest")
    raise "parity failure" unless result.fetch("digest") == expected
    if %w[shadow indexed].include?(mode)
      suffix = mode == "shadow" ? "match" : "indexed"
      raise "fallback" unless result.fetch("metrics") == %w[entity identity neighbors].map { |name| ["#{name}.#{suffix}", 1] }.to_h
    end
    puts JSON.generate([mode, result])
  end
  raise "source drift" unless index.verify["status"] == "ok"
end

__END__
require "knowledge_graph"
require "stringio"
root = ARGV.fetch(0)
graph = KnowledgeIntelligence::GraphSnapshot.load(vault_root: root)
person = graph.records(type: "person").find { |item| !Array(item["emails"]).empty? && !graph.relationships(entity_id: item.id).empty? }
raise "missing test person" unless person
reader = KnowledgeGraph::GraphReader.new(vault_root: root)
rows = [reader.find(person.id).to_h, reader.search(person["emails"].first).map { |m| [m[:entity].to_h, m[:signals]] }]
out = StringIO.new
raise "graph" unless KnowledgeGraph::CLI.run(["--vault", root, "graph", person.id], out: out).zero?
rows << JSON.parse(out.string)
raise "empty comparison" if rows[1].empty? || rows.last["edges"].empty?
puts JSON.generate(digest: Digest::SHA256.hexdigest(JSON.generate(rows)), edges: rows.last["edges"].size,
                   metrics: defined?(KnowledgeSDK::IndexReads) && KnowledgeSDK::IndexReads.metrics)
