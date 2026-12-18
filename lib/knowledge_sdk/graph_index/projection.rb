# frozen_string_literal: true

module KnowledgeSDK
  class GraphIndex
    class Projection
      SCHEMA = <<~SQL.freeze
        PRAGMA user_version=1;
        CREATE TABLE index_metadata (key TEXT PRIMARY KEY, value TEXT NOT NULL);
        CREATE TABLE documents (path TEXT PRIMARY KEY, document_id TEXT UNIQUE, bytes INTEGER NOT NULL,
          sha256 TEXT NOT NULL, sensitivity TEXT NOT NULL);
        CREATE TABLE entities (id TEXT PRIMARY KEY REFERENCES documents(document_id), type TEXT NOT NULL,
          status TEXT, redirect_id TEXT, sensitivity TEXT NOT NULL);
        CREATE INDEX entity_type ON entities(type,status);
        CREATE TABLE aliases (value_hash TEXT, field TEXT, entity_id TEXT REFERENCES entities(id),
          PRIMARY KEY(value_hash,field,entity_id)) WITHOUT ROWID;
        CREATE TABLE identifiers (kind TEXT, value_hash TEXT, entity_id TEXT REFERENCES entities(id),
          PRIMARY KEY(kind,value_hash,entity_id)) WITHOUT ROWID;
        CREATE TABLE relationships (id TEXT PRIMARY KEY REFERENCES entities(id), subject_id TEXT NOT NULL,
          predicate TEXT NOT NULL, object_id TEXT NOT NULL, valid_from TEXT, valid_to TEXT, status TEXT, retracted_at TEXT);
        CREATE INDEX forward_edges ON relationships(subject_id,predicate,object_id);
        CREATE INDEX reverse_edges ON relationships(object_id,predicate,subject_id);
        CREATE TABLE backlinks (target TEXT, source_path TEXT REFERENCES documents(path), field TEXT,
          PRIMARY KEY(target,source_path,field)) WITHOUT ROWID;
        CREATE TABLE captures (id TEXT PRIMARY KEY REFERENCES documents(document_id), kind TEXT NOT NULL,
          status TEXT NOT NULL, captured_at TEXT NOT NULL, sensitivity TEXT NOT NULL, source_hash TEXT NOT NULL);
        CREATE INDEX capture_time ON captures(kind,status,captured_at,id);
        CREATE TABLE link_dependencies (target_hash TEXT, source_path TEXT REFERENCES documents(path),
          PRIMARY KEY(target_hash,source_path)) WITHOUT ROWID;
        CREATE INDEX dependencies_source ON link_dependencies(source_path);
        CREATE INDEX backlinks_source ON backlinks(source_path);
        CREATE INDEX aliases_entity ON aliases(entity_id);
        CREATE INDEX identifiers_entity ON identifiers(entity_id);
        CREATE TABLE search_tokens (token_hash TEXT, field TEXT, document_id TEXT REFERENCES documents(document_id),
          PRIMARY KEY(token_hash,field,document_id)) WITHOUT ROWID;
        CREATE INDEX tokens_document ON search_tokens(document_id);
      SQL

      def initialize(db, root, key)
        @db, @key = db, key
        @search = KnowledgeCapture::Search.new(vault_root: root)
        @identity = KnowledgeGraph::IdentityResolver.new(repository: nil)
        @statements = {}
      end

      # GraphSnapshot still parses and resolves links in the changed subset.
      # Add destinations that survived from the immutable base generation.
      class PartialGraph < KnowledgeIntelligence::GraphSnapshot
        def initialize(records, existing)
          @existing = existing
          super(records)
        end

        def resolve_link(value)
          match = LINK.match(value.to_s)
          match && @existing[match[1].sub(/\.md\z/, "")]
        end
      end

      def write(source, generation, selected: nil, sequence: nil)
        @db.execute_batch(SCHEMA) unless selected
        @db.transaction do
          if selected
            selected.each { |path| remove(path) }
            @db.execute("DELETE FROM index_metadata")
          end
          source.settings.merge("source" => source.digest, "generation" => generation, "format" => FORMAT,
                                "dependencies" => 1, "audit_offset" => sequence).each do |k, v|
            insert("index_metadata", k, JSON.generate(v))
          end
          records, links = [], []
          source.each_document(selected) do |path, size, sha, record, body, data|
            capture = record.is_a?(KnowledgeCapture::Capture)
            visibility = capture ? record.sensitivity : data.fetch("sensitivity", "private")
            insert("documents", path, record ? record.id : data["id"], size, sha, visibility)
            body.scan(/\[\[([^\]\n|#]+)(?:#[^\]\n|]*)?(?:\|[^\]\n]*)?\]\]/).flatten.uniq.each do |target|
              links << [target.sub(/\.md\z/, ""), path, "body"]
            end
            add_capture(record) if capture
            data.each do |field, values|
              Array(values).each do |value|
                match = KnowledgeIntelligence::GraphSnapshot::LINK.match(value.to_s)
                next unless match
                target = match[1].sub(/\.md\z/, "")
                if capture || !record
                  links << [target, path, field]
                else
                  dependency(target, path)
                end
              end
            end
            records << record if record && !capture
          end
          if selected
            existing = {}
            @db.execute("SELECT path,id FROM entities JOIN documents ON document_id=id") do |path, id|
              existing[path.sub(/\.md\z/, "")] = id
            end
            records.each { |r| existing[r.path.sub(/\.md\z/, "")] = r.id }
            graph = PartialGraph.new(records, existing)
          else
            graph = KnowledgeIntelligence::GraphSnapshot.new(records)
          end
          records.each { |record| add_entity(record, graph) }
          paths = {}
          @db.execute("SELECT path,document_id FROM documents") do |path, id|
            paths[path.sub(/\.md\z/, "")] = id || path
          end
          links.each do |target, path, field|
            dependency(target, path)
            destination = paths[target]
            insert("backlinks", destination, path, field) if destination
          end
        end
      ensure
        @statements.each_value(&:close)
      end

      private

      def dependency(target, path)
        insert("link_dependencies", GraphIndex.tag(@key, "target", target), path)
      end

      def remove(path)
        id = @db.get_first_value("SELECT document_id FROM documents WHERE path=?", [path])
        if id
          %w[aliases identifiers].each { |table| @db.execute("DELETE FROM #{table} WHERE entity_id=?", [id]) }
          @db.execute("DELETE FROM search_tokens WHERE document_id=?", [id])
          %w[captures relationships entities].each { |table| @db.execute("DELETE FROM #{table} WHERE id=?", [id]) }
        end
        %w[link_dependencies backlinks].each { |table| @db.execute("DELETE FROM #{table} WHERE source_path=?", [path]) }
        @db.execute("DELETE FROM documents WHERE path=?", [path])
      end

      def insert(table, *values)
        # Only fixed internal table names reach this method. Duplicate document
        # and entity IDs are errors, never replacements.
        verb = %w[backlinks search_tokens link_dependencies].include?(table) ? "INSERT OR IGNORE" : "INSERT"
        statement = @statements[table] ||= @db.prepare("#{verb} INTO #{table} VALUES (#{(['?'] * values.length).join(',')})")
        statement.execute!(*values)
      end

      def add_capture(record)
        insert("captures", record.id, record.kind, record.status, record.captured_at.to_f.to_s,
               record.sensitivity, GraphIndex.tag(@key, "source", [record.source, record.canonical_url, record.url]))
        @search.token_fields(record).each { |field, words| tokens(record.id, field, words) }
      end

      def tokens(id, field, words)
        words.uniq.each { |word| insert("search_tokens", GraphIndex.tag(@key, "term", word), field, id) }
      end

      def add_entity(record, graph)
        insert("entities", record.id, record.type, record["record_status"], graph.resolve_link(record["merged_into"]),
               record["sensitivity"] || "private")
        names, identifiers = @identity.index_terms(record)
        names.each { |field, value| insert("aliases", GraphIndex.tag(@key, "alias", value), field, record.id) }
        identifiers.each { |kind, value| insert("identifiers", kind, GraphIndex.tag(@key, kind, value), record.id) }
        KnowledgeGraph::IdentityResolver::NAME_FIELDS.each do |field|
          tokens(record.id, field, Array(record[field]).flat_map { |value| @search.tokenize(value) })
        end
        record.data.each_key do |field|
          graph.reference_ids(record, field).each { |id| insert("backlinks", id, record.path, field) }
        end
        return unless record.type == "relationship"

        values = %w[subject_id predicate object_id valid_from valid_to relationship_status retracted_at].map do |field|
          record[field]&.to_s
        end
        insert("relationships", record.id, *values)
      end
    end
  end
end
