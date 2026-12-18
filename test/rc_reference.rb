# frozen_string_literal: true

module KnowledgeSDK
  class SemanticIndex
    # Rank documents once per list. Never mix incomparable raw scores.
    module Ranking
      module_function

      def normalize(text)
        text.unicode_normalize(:nfc).downcase.tr("ё", "е").scan(/[\p{L}\p{N}]+/u)
      end

      def lexical(query, chunks)
        terms = normalize(query)
        return [] if terms.empty?

        phrase = terms.join(" ")
        wanted = terms.uniq
        hits = []
        chunks.each do |key, (id, _, line, _)|
          words = normalize(line)
          overlap = (words & wanted).length
          next if overlap.zero?

          score = overlap.fdiv(wanted.length)
          score += 1 if words.join(" ").include?(phrase)
          score += 1 if words == terms
          hits << { id: id, chunk: key, score: score }
        end
        hits.sort_by { |h| [-h[:score], h[:id], h[:chunk]] }
      end

      def combine(chunks, lexical, semantic, limit)
        candidates = {}
        { lexical: lexical, semantic: semantic }.each do |channel, hits|
          hits.uniq { |h| h[:id] }.first([limit, 50].max).each_with_index do |hit, i|
            id, key = hit.values_at(:id, :chunk)
            row = candidates[id] ||= { id: id, score: 0.0, sources: {} }
            _, hash, _, path = chunks.fetch(key)
            row[:sources][channel] = { rank: i + 1, path: path, chunk: key, sha256: hash }
            row[:score] += 1.0 / (61 + i)
          end
        end
        candidates.values.sort_by do |row|
          [-row[:score], row[:sources].dig(:lexical, :rank) || Float::INFINITY, row[:id]]
        end.first(limit)
      end
    end
  end
end
