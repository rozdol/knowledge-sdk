# frozen_string_literal: true

# KG_BASELINE must point to a trusted checkout of the original SDK.
require_relative "graph_index_metrics"
require "open3"
require "rbconfig"
require "stringio"

program = DATA.read
baseline = File.realpath(ENV.fetch("KG_BASELINE"))
current = File.expand_path("..", __dir__)
Dir.mktmpdir do |home|
  root = File.realpath(home) + "/synthetic"
  KnowledgeSDK.config_path = File.join(home, "config.yml")
  plugin = File.join(current, "plugins/personal-crm")
  FileUtils.mkdir_p(["#{root}/_System/Schema", "#{root}/People", "#{root}/Captures", "#{root}/Relationships"])
  FileUtils.cp_r("#{plugin}/schemas", "#{root}/_System/Schema/Entity Types")
  FileUtils.cp_r("#{plugin}/relationship_types", "#{root}/_System/Relationship Types")
  1000.times do |n|
    id = n.to_s.rjust(26, "0")
    person = "person_#{id}"
    File.write("#{root}/People/#{id}.md", <<~MD)
      ---
      id: #{person}
      type: person
      name: Synthetic #{n}
      emails: [user#{n}@example.test]
      record_status: active
      sensitivity: private
      ---
    MD
    File.write("#{root}/Captures/#{id}.md", <<~MD)
      ---
      id: capture_#{id}
      type: capture
      kind: idea
      title: "Тема #{n} ёлка"
      captured_at: "2026-08-06T12:00:00Z"
      created_by: user
      review_state: unreviewed
      status: inbox
      sensitivity: private
      source: test
      ---
      café alpha-beta #{n.zero? ? "needle" : "common"}
    MD
    next if n.zero?
    File.write("#{root}/Relationships/#{id}.md", <<~MD)
      ---
      id: relationship_#{id}
      type: relationship
      subject_id: person_#{(n - 1).to_s.rjust(26, "0")}
      object_id: #{person}
      predicate: knows
      relationship_status: asserted
      valid_from: "2025"
      record_status: active
      sensitivity: private
      ---
    MD
  end
  measure("build", 1) { [KnowledgeSDK::GraphIndex.new(vault_root: root).build.fetch("status")] }
  puts "bytes=#{Dir.glob("#{home}/graph-index-v1/*/*.sqlite3").sum { |p| File.size(p) }}"
  expected = {}
  %w[v18 legacy shadow indexed].each do |mode|
    switches = KnowledgeSDK::IndexReads::SCENARIOS.map { |name| [name, mode] }.to_h
    switches["dataset_db"] = KnowledgeSDK.dataset_path(root).to_s
    File.write(KnowledgeSDK.config_path, YAML.dump("version" => 1, "graph_reads" => { root => switches }))
    %w[rare broad identity graph].each do |op|
      sdk = mode == "v18" ? baseline : current
      env = { "KG_CONFIG" => KnowledgeSDK.config_path, "KG_DATASET_DB" => nil, "KG_VAULT" => nil }
      output, error, status = Open3.capture3(env, RbConfig.ruby, "-I#{sdk}/lib", "-e", program, root, op)
      raise error unless status.success?
      data = JSON.parse(output)
      puts JSON.generate([mode, op, data])
      expected[op] ||= data["digest"]
      raise "different response" unless data["digest"] == expected[op]
      if %w[shadow indexed].include?(mode)
        suffix = mode == "shadow" ? "match" : "indexed"
        raise "unexpected fallback" unless data["metrics"].values == [4] && data["metrics"].keys.first.end_with?(".#{suffix}")
      end
    end
  end
end

__END__
require "knowledge_graph"
require "stringio"
require "fiddle"
root, op = ARGV
digests = []
times = Array.new(4) do
  start = Process.clock_gettime(Process::CLOCK_MONOTONIC)
  rows = case op
         when "rare", "broad"
           KnowledgeCapture::Search.new(vault_root: root).query(op == "rare" ? "needle" : "елка", include_ids: true)
         when "identity"
           KnowledgeGraph::GraphReader.new(vault_root: root).search("user501@example.test").map { |m| [m[:entity].to_h, m[:signals]] }
         when "graph"
           out = StringIO.new
           raise "graph" unless KnowledgeGraph::CLI.run(["--vault", root, "graph", "person_" + "501".rjust(26, "0")], out: out).zero?
           JSON.parse(out.string)
         end
  elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - start
  digests << Digest::SHA256.hexdigest(JSON.generate(rows))
  (elapsed * 1000).round(2)
end
raise "drift" unless digests.uniq.one?
data = "\0".b * 256
fn = Fiddle::Function.new(Fiddle::Handle::DEFAULT["getrusage"], [Fiddle::TYPE_INT, Fiddle::TYPE_VOIDP], Fiddle::TYPE_INT)
raise "getrusage" unless fn.call(0, data).zero?
peak = data.byteslice(32, 8).unpack1("l!") / (RUBY_PLATFORM.include?("darwin") ? 1048576.0 : 1024.0)
puts JSON.generate(first: times.first, repeat: times.drop(1).sort[1], mib: peak.round(1), digest: digests.first,
                   metrics: defined?(KnowledgeSDK::IndexReads) && KnowledgeSDK::IndexReads.metrics)
