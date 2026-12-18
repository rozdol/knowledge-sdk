# frozen_string_literal: true

require_relative "../lib/knowledge_graph"

def contents(index)
  index.send(:with_snapshot) do |snap|
    db = snap.instance_variable_get(:@db)
    names = db.execute("SELECT name FROM sqlite_master WHERE type='table'").flatten
    names.each_with_object({}) do |name, result|
      rows = db.execute("SELECT * FROM #{name}")
      rows = rows.reject { |row| %w[generation audit_offset].include?(row.first) } if name == "index_metadata"
      result[name] = [rows.size, Digest::SHA256.hexdigest(rows.map { |r| JSON.generate(r) }.sort.join("\n"))]
    end
  end
end

base = Pathname.new(ARGV.fetch(0)).realpath
abort "expected synthetic acceptance root" unless %r{\A/(private/)?tmp/pkg-acceptance-run_[0-9A-Z]{26}\z}.match?(base.to_s)
Dir.mktmpdir do |home|
  KnowledgeSDK.config_path = File.join(home, "config.yml")
  root = Pathname.new(home).join("stand")
  FileUtils.cp_r(base, root)
  index = KnowledgeSDK::GraphIndex.new(vault_root: root)
  index.build
  before = contents(index)
  files = Dir.glob(root.join("People/**/*.md").to_s).sort.first(8)
  raise "fixture" unless files.size == 8
  # Simulate one batch of external changes, including a move and a deletion
  # with intentionally dangling references. No Engine executes these inputs.
  File.rename(files[0], root.join("People/moved.md"))
  File.unlink(files[1])
  files.drop(2).each do |file|
    doc = KnowledgeGraph::MarkdownDocument.parse(File.read(file))
    File.write(file, YAML.dump(doc.frontmatter.merge("sensitivity" => "restricted")) + "---\n" + doc.body)
  end
  root.join("external.md").write("[[People/moved]]")
  parsed = 0
  trace = TracePoint.new(:call) do |event|
    parsed += 1 if event.method_id == :add_entity && event.defined_class == KnowledgeSDK::GraphIndex.const_get(:Projection)
  end
  trace.enable { index.sync(changed_paths: ["external.md"]) }
  incremental = contents(index)
  raise "not incremental" unless parsed > 0 && parsed < before.fetch("entities").first
  raise "no change" if incremental == before
  index.rebuild
  full = contents(index)
  raise "different tables #{full.keys.reject { |key| full[key] == incremental[key] }}" unless incremental == full
  puts JSON.generate(changed: 10, entities_processed: parsed, tables: full.transform_values(&:first))
end
