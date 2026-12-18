# frozen_string_literal: true

require "open3"
require "tmpdir"
require "json"
require "digest"

unless ARGV.first == "--worker"
  baseline = nil
  %w[v18 copy auto].each do |mode|
    sdk = mode == "v18" ? ENV.fetch("KG_BASELINE") : File.expand_path("..", __dir__)
    out, err, status = Open3.capture3({"KG_VALIDATION_COPY" => mode},
      RbConfig.ruby, "-I#{sdk}/lib", __FILE__, "--worker")
    abort err unless status.success?
    results = JSON.parse(out)
    baseline ||= results
    abort "#{mode} mismatch: #{baseline.keys.select { |k| results[k] != baseline[k] }}" unless results == baseline
    puts "#{mode} matched #{results.size} cases, #{results.values.count { |r| r.first == "ok" }} accepted"
  end
  exit
end

require "knowledge_graph"

# Compare success summaries and warnings as well as errors. Normalize only
# the randomized candidate root and retain only digests in the parent.
module Diagnostics
  def capture3(env, *args)
    super.tap do |out, err, status|
      streams = [out, err].map { |text| text.gsub(env.fetch("VAULT_ROOT"), "<candidate>") }
      $diagnostics = Digest::SHA256.hexdigest(JSON.generate([status.exitstatus, *streams]))
    end
  end
end
Open3.singleton_class.prepend(Diagnostics)
Context = Struct.new(:transaction)
results = {}
Dir.mktmpdir do |home|
  KnowledgeSDK.config_path = File.join(home, "config.yml")
  root = File.join(home, "vault")
  Dir.mkdir(root)
  check = lambda do |profile, label, valid, writes, deletes = []|
    validator = KnowledgeGraph::ExternalValidator.new(
      vault_root: root, validator_path: File.join(KnowledgeSDK.root, "validators", profile, "validate_vault.rb")
    )
    tx = KnowledgeGraph::Transaction.new(vault_root: root)
    writes.each { |path, text| tx.write(path, text) }
    deletes.each { |path| tx.delete(path) }
    $diagnostics = nil
    begin
      validator.call(Context.new(tx))
      abort "unexpected success #{label}" unless valid
      results[label] = "ok"
    rescue KnowledgeGraph::ValidationError => e
      abort "unexpected rejection #{label}: #{e.message}" if valid
      results[label] = Digest::SHA256.hexdigest(e.message)
    end
    raise "validator skipped" unless $diagnostics
    results[label] = [results[label], $diagnostics]
  end
  File.write(File.join(root, "Human.md"), "# Human\r\n")
  check.call("generic", "ordinary", true, {})
  check.call("generic", "capture", false, {"Captures/bad.md" => "---\ntype: capture\n---\n"})
  check.call("generic", "hidden", false, {".sync.icloud" => ""})
  check.call("generic", "conflict", false, {"deep/Conflicted Copy.txt" => ""})
  plugin_root = File.join(KnowledgeSDK.root, "plugins/personal-crm")
  FileUtils.mkdir_p(File.join(root, "_System"))
  FileUtils.mkdir_p(File.join(root, "_System/Schema"))
  FileUtils.cp_r(File.join(plugin_root, "schemas"), File.join(root, "_System/Schema/Entity Types"))
  FileUtils.cp_r(File.join(plugin_root, "relationship_types"), File.join(root, "_System/Relationship Types"))
  alice = <<~MARKDOWN
    ---
    id: person_01K1D9VB96W7CS7F4M7K8Q2Z0A
    type: person
    schema_version: 1
    name: Alice
    aliases: []
    record_status: active
    created_at: 2026-07-29T10:00:00+03:00
    updated_at: 2026-07-29T10:00:00+03:00
    created_by: human
    updated_by: human
    tags: [entity/person]
    tier: active
    sensitivity: private
    data_origin: given_by_subject
    is_self: true
    ---
    # Alice
  MARKDOWN
  relationship_path = File.join(root, "Relationships/likes/relationship_01K1DEG5AB7ZQ9H4N2VCR8Q4ZM.md")
  valid_relationship = <<~MARKDOWN
    ---
    id: relationship_01K1DEG5AB7ZQ9H4N2VCR8Q4ZM
    type: relationship
    schema_version: 1
    record_status: active
    created_at: 2026-07-29T10:00:00+03:00
    updated_at: 2026-07-29T10:00:00+03:00
    created_by: human
    updated_by: human
    tags: [entity/relationship, relationship/likes]
    subject: "[[People/Alice|Alice]]"
    subject_id: person_01K1D9VB96W7CS7F4M7K8Q2Z0A
    predicate: likes
    object: "[[Concepts/Interests/Skiing|Skiing]]"
    object_id: interest_01K1DCC8Q6V4R5T7S2NXB8K4QW
    relationship_status: asserted
    confidence: confirmed
    asserted_by: human
    asserted_at: 2026-07-29T10:00:00+03:00
    sensitivity: private
    data_origin: given_by_subject
    ---
  MARKDOWN
  person = "People/Alice.md"
  FileUtils.mkdir_p(File.join(root, "People"))
  File.write(File.join(root, person), alice)
  profile = "personal_crm"
  check.call(profile, "clean", true, {})
  check.call(profile, "duplicate_id", false, {"People/B.md" => alice})
  check.call(profile, "two_self", false, {"People/B.md" => alice.sub("Z0A", "Z0B")})
  check.call(profile, "unknown", true, {person => alice.sub("tier:", "custom: [one, two]\ntier:")})
  check.call(profile, "broken_link", false, {relationship_path.delete_prefix(root + "/") => valid_relationship})
  check.call(profile, "malformed", false, {person => alice.sub("aliases: []", "aliases: [")})
  check.call(profile, "sensitivity", false, {person => alice.sub("private", "invalid")})
  check.call(profile, "placeholder", false, {"pending.icloud" => ""})
  check.call(profile, "conflicted", false, {"x conflicted copy.txt" => ""})
  schema = "_System/Schema/Entity Types/Person.md"
  check.call(profile, "missing_schema", false, {}, [schema])
  dataset = alice.sub(/person_/, "dataset_").sub("type: person", "type: dataset")
                 .sub("entity/person", "entity/dataset").sub("is_self: true", <<~FIELDS.strip)
                   dataset_slug: weight
                   dataset_kind: custom
                   storage_backend: sqlite
                   storage_table: weight
                   purpose: Test
                 FIELDS
  datasets = {"Datasets/A.md" => dataset}
  check.call(profile, "dataset", true, datasets)
  check.call(profile, "slug", false, datasets.merge("Datasets/B.md" => dataset.sub("Z0A", "Z0B")))
  File.write(File.join(root, person), alice.sub("private", "invalid"))
  check.call(profile, "unchanged_error", false, {"Human.md" => "# Edited"})
  check.call(profile, "repair", true, {person => alice})
  check.call(profile, "delete", true, {}, [person])
  if ENV["KG_ACCEPTANCE_ROOT"]
    root = File.realpath(ENV.fetch("KG_ACCEPTANCE_ROOT"))
    abort "expected synthetic corpus" unless %r{\A/(private/)?tmp/pkg-acceptance-run_[0-9A-Z]{26}\z}.match?(root)
    check.call(profile, "stress", true, {})
    check.call(profile, "stress_conflict", false, {"pending.icloud" => ""})
  end
end
puts JSON.generate(results)
