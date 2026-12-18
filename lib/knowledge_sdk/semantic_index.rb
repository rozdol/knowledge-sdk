# frozen_string_literal: true

require "json"
require_relative "semantic/projection"
require_relative "semantic/store"
require_relative "semantic/ranking"
require_relative "semantic/stream"

module KnowledgeSDK
  class SemanticIndex
    class Unsafe < KnowledgeSDK::Error; end

    # The strict constructor remains the build API. A reader can survive a
    # missing model package, obsolete name or unavailable local weights.
    def self.for_search(**options)
      new(**options)
    rescue LoadError, ArgumentError, TypeError
      raise unless options[:model]

      new(**options.merge(model: nil, weights: nil)).tap do |reader|
        reader.instance_variable_set(:@fallback, :unavailable)
      end
    end

    def initialize(vault_root:, directory:, model: nil, context: nil, policy: nil,
                   allow_private: false, grants: nil, weights: nil)
      @root = File.realpath(vault_root)
      @store = Store.new(directory, @root)
      return if model.nil? && !grants

      raise ArgumentError unless [context, policy].all? { |s| s.is_a?(String) && !s.empty? }
      raise ArgumentError unless grants.respond_to?(:call) && [true, false].include?(allow_private)

      @projection = Projection.new(@root, grants, allow_private)
      return if model.nil?

      require_relative "semantic/model"
      @model = Model.new(model, weights)
      @scope = {
        "context" => Digest::SHA256.hexdigest(context), "policy" => Digest::SHA256.hexdigest(policy),
        "private" => allow_private, "model" => @model.digest, "dimension" => @model.dimension,
        "normalization" => Model::NORMALIZATION, "split" => Projection::VERSION
      }
    end

    def sync
      return { mode: :disabled } unless @model

      StorageGate.read(@root) do
        @store.lock(create: true) do |previous|
          same = previous && previous["scope"] == @scope
          old = @store.db if same
          retained = {}
          old.execute("SELECT k FROM chunks") { |row| retained[row.first] = true } if old
          signature, count = inventory { |key| retained.delete(key) } if same
          if same && retained.empty? && previous["count"] == count
            next summary(previous, 0)
          end
          @store.clear if previous && (!same || !retained.empty?)
          snapshot = header(count)
          embedded = 0
          populate = lambda do |db|
            actual = inventory do |key, entry|
              values = old && old.get_first_row("SELECT terms,vector,norm FROM chunks WHERE k=?", [key])
              unless values
                values = Stream.encode(@model, entry[2])
                embedded += 1
              end
              insert(db, [key, entry.first, *values])
            end
            raise Unsafe if same && actual != [signature, count]
            signature, count = actual
            snapshot["count"] = count
          end
          ok = @store.publish(snapshot, populate) do
            valid = inventory == [signature, count]
            @store.clear unless valid
            valid
          end
          ok ? summary(snapshot, embedded) : { mode: :stale }
        end
      end
    end
    alias build sync

    def search(query, limit: 10)
      return [] unless @model
      raise ArgumentError unless limit.is_a?(Integer) && limit.between?(1, 1000)

      ranked(query, limit, false) || []
    end

    # Explicit read-only retrieval API. No model selection, sync or actions here.
    def retrieve(query, mode: :lexical, limit: 10)
      raise ArgumentError unless [:lexical, :hybrid].include?(mode) && @projection
      raise ArgumentError unless limit.is_a?(Integer) && limit.between?(1, 1000)
      raise ArgumentError unless query.is_a?(String) && query.valid_encoding?
      return lexical_result(query, limit, nil) if mode == :lexical
      return lexical_result(query, limit, @fallback || :disabled) unless @model

      begin
        result = ranked(query, limit, true)
      rescue Unsafe, SystemCallError, JSON::ParserError, SQLite3::Exception
        return lexical_result(query, limit, :unavailable)
      end
      result.is_a?(Hash) ? result : lexical_result(query, limit, :unavailable)
    end

    def purge!
      @store.lock(create: false) { @store.clear }
      @projection.reset if @projection
    end

    private

    def lexical_result(query, limit, fallback)
      StorageGate.read(@root) do
        @store.verify_root!
        chunks = @projection.call
        hits = Ranking.combine(chunks, Ranking.lexical(query, chunks), [], limit)
        raise Unsafe unless chunks == @projection.call

        @store.verify_root!
        { mode: :lexical, fallback: fallback, hits: hits }
      end
    end

    def inventory
      digest = Digest::SHA256.new
      count = 0
      @projection.each_chunk do |key, chunk|
        digest.update(key)
        count += 1
        yield key, chunk if block_given?
      end
      [digest.digest, count]
    end

    def insert(db, row)
      row = row.dup
      row[2] = SQLite3::Blob.new(row[2])
      row[3] = SQLite3::Blob.new(row[3])
      db.execute("INSERT INTO chunks VALUES(?,?,?,?,?)", row)
    end

    def header(count)
      { "scope" => @scope, "generation" => SecureRandom.hex(16), "count" => count }
    end

    def summary(snapshot, count)
      { mode: :semantic, generation: snapshot.fetch("generation"),
        chunks: snapshot.fetch("count"), embedded: count }
    end

    # A missing grant invalidates the slot even when its score was zero.
    # After unlink the locked reader still owns the old descriptor.
    def prune(allowed, excluded)
      source = @store.db
      @store.clear
      return if allowed.empty?

      info = header(0)
      populate = lambda do |db|
        source.execute("SELECT * FROM chunks") do |row|
          next unless allowed.key?(row.first) && !excluded.key?(row.first)

          insert(db, row)
          info["count"] += 1
        end
      end
      @store.publish(info, populate) { info["count"].positive? }
    end

    def ranked(query, limit, hybrid)
      StorageGate.read(@root) do
        @store.lock(create: false) do |snapshot|
          next unless snapshot && snapshot.dig("scope", "context") == @scope["context"]
          if snapshot["scope"] != @scope
            @store.clear
            next
          end
          allowed = @projection.tickets
          excluded = {}
          # Rotate through source rows as well as validating both channel
          # frontiers. An omitted file notification cannot hide a stale hit.
          page = @store.db.execute("SELECT rowid,k FROM chunks WHERE rowid>? ORDER BY rowid LIMIT 64", [@cursor || 0])
          @cursor = page.size < 64 ? 0 : page.last.first
          audit = page.map(&:last).select { |key| allowed.key?(key) }
          unless audit.empty?
            verified = @projection.call(audit.map { |key| allowed.fetch(key) }.uniq)
            audit.each { |key| excluded[key] = true unless verified.key?(key) }
          end
          width = hybrid ? [50, limit].max : limit
          # Each channel has independent scores. Refill after excluding any
          # invalid source, so no rejected row contributes a rank or a cutoff.
          attempts = 0
          loop do
            attempts += 1
            lexical, semantic, matched = Stream.scan(@store.db, query, @model, width, hybrid, allowed, excluded)
            keys = (lexical + semantic).map { |h| h[:chunk] }.uniq
            paths = keys.map { |key| allowed.fetch(key) }.uniq
            chunks = @projection.call(paths)
            rejected = keys.reject { |key| chunks.key?(key) }
            unless rejected.empty?
              rejected.each { |key| excluded[key] = true }
              if attempts >= 4
                @store.clear
                break
              end
              next if excluded.size < snapshot["count"]
            end
            prune(allowed, excluded) if matched < snapshot["count"] || !excluded.empty?
            break unless rejected.empty?
            break if hybrid && matched < allowed.size

            result = hybrid ? { mode: :hybrid, hits: Ranking.combine(chunks, lexical, semantic, limit) } : semantic
            if chunks != @projection.call(paths)
              @store.clear
              break
            end
            break result
          end
        end
      end
    end
  end
end
