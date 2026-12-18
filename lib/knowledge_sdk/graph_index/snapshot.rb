# frozen_string_literal: true

module KnowledgeSDK
  class GraphIndex
    # Rank complete, non-restricted fields only. Projected Gateway reads use candidates.
    class Snapshot
      attr_reader :generation

      def initialize(db, root, secret, generation)
        @root, @documents = root, {}
        @db, @secret, @generation = db, secret, generation
        @search = KnowledgeCapture::Search.new(vault_root: root)
      end

      def capture_matches(query, full_access_ids:)
        rank_terms(@search.tokenize(query).uniq, full_access_ids)
      end

      def rank_terms(words, full_access_ids)
        terms = words.map { |term| GraphIndex.tag(@secret, "term", term) }
        scores = Hash.new(0.0)
        times = {}
        condition = "c.sensitivity != 'restricted' AND c.status != 'deleted'"
        if terms.empty?
          @db.execute("SELECT id,captured_at FROM captures c WHERE #{condition}") do |id, time|
            next if full_access_ids && !full_access_ids.include?(id)
            scores[id] = 1.0
            times[id] = time
          end
        end
        terms.each_slice(400) do |slice|
          sql = <<~SQL
            SELECT c.id,c.captured_at,t.field FROM search_tokens t JOIN captures c ON c.id=t.document_id
            WHERE #{condition} AND t.token_hash IN (#{(["?"] * slice.size).join(",")})
          SQL
          @db.execute(sql, slice) do |id, time, field|
            next if full_access_ids && !full_access_ids.include?(id)
            scores[id] += KnowledgeCapture::Search::TOKEN_WEIGHTS.fetch(field)
            times[id] = time
          end
        end
        scores.sort_by { |id, score| [-score, -times.fetch(id).to_f, id] }
      end
    end
    private_constant :Snapshot
  end
end
