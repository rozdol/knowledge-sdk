# frozen_string_literal: true

require_relative "graph_index_metrics"

root = Pathname.new(ARGV.fetch(0)).realpath
abort "expected synthetic acceptance root" unless %r{\A/(private/)?tmp/pkg-acceptance-run_[0-9A-Z]{26}\z}.match?(root.to_s)
Dir.mktmpdir do |home|
  KnowledgeSDK.config_path = File.join(home, "config.yml")
  index = KnowledgeSDK::GraphIndex.new(vault_root: root)
  measure("build", 1) { [index.build.fetch("status")] }
  puts "bytes=#{Dir.glob("#{home}/graph-index-v1/*/*.sqlite3").sum { |p| File.size(p) }}"
  expected = measure("markdown graph") do
    graph = KnowledgeIntelligence::GraphSnapshot.load(vault_root: root)
    rows = []
    graph.records_by_id.each_value do |r|
      rows << ["entity", r.id, r.type, r.path, r["record_status"], graph.resolve_link(r["merged_into"])]
      if r.type == "relationship"
        fields = %w[subject_id predicate object_id valid_from valid_to relationship_status]
        rows << ["edge", r.id, *fields.map { |field| r[field]&.to_s }]
      end
      r.data.each_key do |field|
        graph.reference_ids(r, field).each { |id| rows << ["link", id, r.path, field] }
      end
    end
    rows.sort
  end
  actual = measure("verified graph") do
    index.send(:with_snapshot) do |snap|
      db = snap.instance_variable_get(:@db)
      entities = db.execute("SELECT 'entity',id,type,path,status,redirect_id FROM entities JOIN documents ON document_id=id")
      edges = db.execute("SELECT 'edge',id,subject_id,predicate,object_id,valid_from,valid_to,status FROM relationships")
      links = db.execute(<<~SQL)
        SELECT 'link',target,source_path,field FROM backlinks JOIN documents ON path=source_path
        JOIN entities ON id=document_id WHERE field!='body'
      SQL
      warn "entities=#{entities.size} edges=#{edges.size} links=#{links.size}"
      (entities + edges + links).sort
    end
  end
  abort "graph mismatch" unless actual == expected

  # Separately check all normalized identity tuples without printing candidate values.
  graph = KnowledgeIntelligence::GraphSnapshot.load(vault_root: root)
  resolver = KnowledgeGraph::IdentityResolver.new(repository: nil)
  index.send(:with_snapshot) do |snap|
    key = snap.instance_variable_get(:@secret)
    db = snap.instance_variable_get(:@db)
    aliases, identifiers = [], []
    graph.records_by_id.each_value do |record|
      names, strong = resolver.index_terms(record)
      names.each { |field, name| aliases << [field, KnowledgeSDK::GraphIndex.tag(key, "alias", name), record.id] }
      strong.each { |kind, value| identifiers << [kind, KnowledgeSDK::GraphIndex.tag(key, kind, value), record.id] }
    end
    abort "alias mismatch" unless aliases.sort == db.execute("SELECT field,value_hash,entity_id FROM aliases").sort
    abort "identity mismatch" unless identifiers.sort == db.execute("SELECT kind,value_hash,entity_id FROM identifiers").sort
    puts "aliases=#{aliases.size} identifiers=#{identifiers.size}"
  end
end
