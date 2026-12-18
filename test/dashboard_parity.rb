# frozen_string_literal: true

require_relative "../lib/knowledge_graph"
require "open3"
require "tmpdir"

program = DATA.read
Dir.mktmpdir do |home|
  KnowledgeSDK.config_path = File.join(home, "config.yml")
  root = File.join(home, "vault")
  Dir.mkdir(root)
  KnowledgeSDK::PluginRegistry.new.install("personal-crm", root)
  engine = KnowledgeGraph::Engine.new(vault_root: root)
  ids = 3.times.map do |n|
    id = "person_" + n.to_s.rjust(26, "0")
    engine.execute(KnowledgeGraph::CreateEntity.new(entity_type: "person", attributes: {
      id: id, name: "Synthetic #{n}", aliases: ["Ёлка #{n}"], tier: "active",
      sensitivity: n == 2 ? "restricted" : "private", data_origin: "public", is_self: n.zero?
    }))
    id
  end
  ids.drop(1).each { |id| engine.link(source: ids.first, predicate: "knows", target: id) }
  3.times do |n|
    engine.execute(KnowledgeGraph::CreateCapture.new(capture_id: "capture_" + n.to_s.rjust(26, "0"),
      kind: "idea", title: "Test #{n}", body: "Synthetic #{ids.last}", source: "test",
      captured_at: "2026-08-06T12:00:00Z", sensitivity: n == 2 ? "restricted" : "private"))
  end
  # An independently edited assertion influences the connector component
  # even though it is neither an interaction nor an edge.
  File.write(File.join(root, "Introduction.md"), <<~MARKDOWN)
    ---
    id: introduction_00000000000000000000000001
    type: introduction
    record_status: active
    assertion_status: asserted
    sensitivity: private
    introducer_id: #{ids.first}
    person_a_id: #{ids[1]}
    person_b_id: #{ids.last}
    ---
  MARKDOWN
  KnowledgeSDK::GraphIndex.new(vault_root: root).build
  reference = nil
  %w[v18 direct indexed].each do |mode|
    sdk = mode == "v18" ? ENV.fetch("KG_BASELINE") : File.expand_path("..", __dir__)
    out, err, status = Open3.capture3({"KG_CONFIG" => KnowledgeSDK.config_path, "KG_DATASET_DB" => nil, "KG_VAULT" => nil},
      RbConfig.ruby, "-I#{sdk}/lib", "-e", program, root, mode)
    abort err unless status.success?
    results = JSON.parse(out)
    reference ||= results
    abort "#{mode} mismatch #{results.keys.select { |k| results[k] != reference[k] }}" unless reference == results
    puts "#{mode} matched #{results.size} payloads"
  end
end

__END__
require "knowledge_graph"

options = {vault_root: ARGV.first, environment: "read_only", read_only_services: true, read_source_cache: true,
  dataset_engine_factory: ->(*) { raise "unexpected dataset" }, clock: -> { Time.utc(2026, 10, 25) }}
options[:indexed_config] = KnowledgeSDK.config_path if ARGV.last == "indexed"
gateway = AgentPlatform.build(**options)
results = {}
[[], %w[graph:private graph:restricted capture:restricted]].each_with_index do |extra, n|
  agent = AgentPlatform::AgentIdentity.new(id: "test", permissions: %w[graph:read capture:read intelligence:read] + extra)
  person = "person_" + "0" * 26
  [
    ["contacts.list", {"limit" => 1}], ["contacts.list", {"query" => "елка"}],
    ["contacts.top", {}], ["contacts.get", {"entity_id" => person}],
    ["contacts.relations", {"entity_id" => person, "depth" => 2}],
    ["captures.list", {"limit" => 1}], ["captures.list", {"query" => "Synthetic"}],
    ["captures.get", {"capture_id" => "capture_" + "0" * 26}]
  ].each_with_index do |(name, args), i|
    2.times do |page|
      entry = gateway.discover(agent: agent).find { |e| e["capability_id"] == "kg.#{name}" }
      request = gateway.issue_request(invocation_token: entry.fetch("invocation_token"), arguments: args)
      response = gateway.execute(request: request, agent: agent)
      raise "#{name}: #{response.errors}" unless response.success?
      data = response.payload
      raise name if name != "contacts.top" && data["status"] == "unavailable"
      raise "hidden" if n.zero? && JSON.generate(data).include?("person_" + "2".rjust(26, "0"))
      results[[n, i, page].join("-")] = Digest::SHA256.hexdigest(AgentPlatform::Value.canonical_json(data))
      after = data.dig("data", "page", "after")
      break unless after
      args = args.merge("after" => after)
    end
  end
end
puts JSON.generate(results)
