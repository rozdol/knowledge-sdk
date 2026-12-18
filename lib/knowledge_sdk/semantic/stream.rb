# frozen_string_literal: true

module KnowledgeSDK
  class SemanticIndex
    # Keep one best chunk per document for fusion. Periodically trim, bounding
    # the working set to 2k even when every document has a positive score.
    class Top
      def initialize(limit, documents)
        @limit, @documents = limit, documents
        @rows = {}
      end

      def offer(id, key, score)
        return unless score.positive?
        if @floor
          return if score < @floor
          return if score == @floor && (id > @last_id || (id == @last_id && key >= @last_key))
        end

        slot = @documents ? id : key
        old = @rows[slot]
        return if old && (old[:score] > score || (old[:score] == score && old[:chunk] <= key))

        @rows[slot] = { id: id, chunk: key, score: score }
        return if @rows.size < @limit * 2

        keep = hits
        @floor, @last_id, @last_key = keep.last.values_at(:score, :id, :chunk)
        @rows = keep.to_h { |row| [row[@documents ? :id : :chunk], row] }
      end

      def hits
        @rows.values.sort_by { |row| [-row[:score], row[:id], row[:chunk]] }.first(@limit)
      end
    end

    module Stream
      module_function

      def terms(words)
        words.map { |word| Digest::SHA256.hexdigest(word) }.join(" ")
      end

      def encode(model, line)
        vector = model.encode(line)
        raise Unsafe unless vector.size == model.dimension && vector.all?(&:finite?)

        positions = []
        values = []
        vector.each_with_index do |value, i|
          next if value.zero?

          positions << i
          values << value
        end
        packed = values.pack("e*")
        norm = Math.sqrt(packed.unpack("e*").sum { |v| v * v })
        blob = [values.size].pack("S<") + positions.pack("S<*") + packed
        [SQLite3::Blob.new(terms(Ranking.normalize(line))), SQLite3::Blob.new(blob), norm]
      end

      def scan(db, query, model, limit, hybrid, allowed, excluded)
        target = model.encode(query)
        magnitude = Math.sqrt(target.sum { |v| v * v })
        words = Ranking.normalize(query)
        wanted = words.uniq - Ranking::FUNCTION_WORDS
        wanted = words.uniq if wanted.empty?
        phrase = terms(words)
        tokens = wanted.map { |word| Digest::SHA256.hexdigest(word) }
        lexical = Top.new(limit, true)
        semantic = Top.new(limit, hybrid)
        formats = {}
        matched = 0
        db.execute("SELECT k,id,terms,vector,norm FROM chunks") do |key, id, text, bytes, norm|
          next unless allowed.key?(key)

          matched += 1
          next if excluded[key]

          if hybrid && !tokens.empty?
            overlap = tokens.count { |word| text.include?(word) }
            if overlap.positive?
              score = overlap.fdiv(tokens.size)
              score += 1 if text.include?(phrase)
              score += 1 if text == phrase
              lexical.offer(id, key, score)
            end
          end
          next if norm.zero? || magnitude.zero?

          n = bytes.unpack1("S<")
          values = bytes.unpack(formats[n] ||= "@2S<#{n}e*")
          dot = 0.0
          i = 0
          while i < n
            dot += target[values[i]] * values[n + i]
            i += 1
          end
          semantic.offer(id, key, (dot / (norm * magnitude)).clamp(-1.0, 1.0))
        end
        [lexical.hits, semantic.hits, matched]
      end
    end
  end
end
