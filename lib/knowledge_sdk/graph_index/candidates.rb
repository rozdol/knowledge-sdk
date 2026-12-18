# frozen_string_literal: true

module KnowledgeSDK
  class GraphIndex
    # Candidate data lives only for the duration of one verified read.
    class Snapshot
      def capture_ids(terms, restricted:)
        ids = Set.new
        terms.each_slice(400) do |words|
          tags = words.map { |term| GraphIndex.tag(@secret, "term", term) }
          sql = <<~SQL
            SELECT DISTINCT c.id FROM search_tokens t JOIN captures c ON t.document_id=c.id
            WHERE t.token_hash IN (#{(["?"] * tags.size).join(",")})
              AND c.status!='deleted' AND (c.sensitivity!='restricted' OR ?=1)
          SQL
          @db.execute(sql, tags + [restricted ? 1 : 0]) { |row| ids << row.first }
        end
        ids
      end

      def captures(terms, restricted:, rank_limit: nil)
        if rank_limit && !restricted
          ids = rank_terms(terms, nil).first(Integer(rank_limit)).map(&:first)
        else
          return nil if terms.empty?
          ids = capture_ids(terms, restricted: restricted)
          return nil if ids.size * 2 > @db.get_first_value("SELECT count(*) FROM captures")
        end
        ids.map do |id|
          record = document(id)
          KnowledgeCapture::Capture.new(data: record.data, body: record.body, relative_path: record.relative_path)
        end
      end

      def identity(query, strong_only)
        keys = KnowledgeGraph::IdentityResolver.new(repository: nil).lookup_terms(query, strong_only)
        ids = keys.flat_map do |kind, value|
          digest = GraphIndex.tag(@secret, kind, value)
          if kind == "alias"
            @db.execute("SELECT entity_id FROM aliases WHERE value_hash=?", [digest])
          else
            @db.execute("SELECT entity_id FROM identifiers WHERE kind=? AND value_hash=?", [kind, digest])
          end
        end
        CandidateRepository.new(@root, self, ids.flatten.uniq)
      end

      def neighbors(id)
        ids = @db.execute("SELECT id FROM relationships WHERE subject_id=? OR object_id=?", [id, id])
        ids.flatten
      end

      def repository
        CandidateRepository.new(@root, self, [])
      end

      def entity_at(path)
        @db.get_first_value("SELECT id FROM entities JOIN documents ON document_id=id WHERE path=?", [path])
      end

      def entity(id)
        raise Error, "index_entity_missing" unless @db.get_first_value("SELECT 1 FROM entities WHERE id=?", [id])
        document(id)
      end

      private

      def document(id)
        return @documents[id] if @documents.key?(id)
        path, hash = @db.get_first_row("SELECT path,sha256 FROM documents WHERE document_id=?", [id])
        file = @root.join(path)
        raise Error, "stale" unless file.realpath == file && file.ascend.include?(@root)
        bytes = file.binread.force_encoding(Encoding::UTF_8)
        raise Error, "stale" unless Digest::SHA256.hexdigest(bytes) == hash
        doc = KnowledgeGraph::MarkdownDocument.parse(bytes, source: path)
        record = KnowledgeGraph::Record.new(relative_path: path, document: doc)
        @documents[id] = record if @documents.size < 128
        record
      end
    end

    # Reuse the canonical redirect traversal, including its cycle checks.
    class CandidateRepository < KnowledgeGraph::Repository
      def initialize(root, reader, ids)
        super(vault_root: root, registry: nil)
        @reader, @ids = reader, ids
      end

      def find(id)
        @reader.entity(id.to_s)
      end

      def find_by_path(path)
        id = @reader.entity_at(path)
        id && find(id)
      end

      def each_record(&block)
        @ids.map { |id| find(id) }.sort_by(&:relative_path).each(&block)
      end
    end
    private_constant :CandidateRepository
  end
end
