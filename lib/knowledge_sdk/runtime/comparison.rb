# frozen_string_literal: true

module KnowledgeSDK
  module Runtime
    # One disposable, connection-local projection. No migration marker, WAL,
    # SQL file, import callbacks, event bus or additional writer.
    class SQLite
      attr_reader :vault_root

      def initialize(files)
        @vault_root = files.vault_root
        @db = nil
        @db = SQLite3::Database.new(":memory:")
        @db.execute_batch(<<~SQL)
          PRAGMA temp_store=MEMORY;
          CREATE TABLE audit(seq INTEGER PRIMARY KEY, audit_id TEXT NOT NULL,
            fingerprint TEXT NOT NULL, raw BLOB NOT NULL);
          CREATE TABLE receipts(fingerprint TEXT PRIMARY KEY, raw BLOB NOT NULL) WITHOUT ROWID;
        SQL
        @db.transaction do
          files.each_audit do |line|
            event = JSON.parse(line.dup)
            raise Error unless event.is_a?(Hash) && line.end_with?("\n") &&
              event["id"].is_a?(String) && !event["id"].empty? && Files::FINGERPRINT.match?(event["fingerprint"])
            @db.execute("INSERT INTO audit(audit_id,fingerprint,raw) VALUES(?,?,?)",
              [event["id"], event["fingerprint"], SQLite3::Blob.new(line)])
          end
          files.each_receipt do |key, raw|
            receipt = JSON.parse(raw.dup)
            raise Error unless receipt.is_a?(Hash) && receipt["fingerprint"] == key &&
              receipt["result"].is_a?(Hash) && receipt["result"]["intent_type"].is_a?(String)
            @db.execute("INSERT INTO receipts VALUES(?,?)", [key, SQLite3::Blob.new(raw)])
          end
        end
        @db.execute("PRAGMA query_only=ON")
        raise Error unless @db.get_first_value("PRAGMA query_only") == 1 &&
          @db.get_first_value("PRAGMA integrity_check") == "ok"
      rescue StandardError, LoadError
        close
        raise Error, "runtime comparison unavailable", cause: nil
      end

      def each_audit
        return enum_for(__method__) unless block_given?
        cursor = 0
        loop do
          rows = @db.execute("SELECT seq,raw FROM audit WHERE seq>? ORDER BY seq LIMIT 128", [cursor])
          break if rows.empty?
          rows.each do |seq, raw|
            raise Error, "invalid audit projection" unless seq == cursor + 1
            cursor = seq
            yield raw.b
          end
        end
        nil
      end

      def receipt(key)
        Files.receipt_path(key)
        @db.get_first_value("SELECT raw FROM receipts WHERE fingerprint=?", [key])&.b
      end

      def each_receipt
        return enum_for(__method__) unless block_given?
        cursor = ""
        loop do
          rows = @db.execute("SELECT fingerprint,raw FROM receipts WHERE fingerprint>? ORDER BY fingerprint LIMIT 128", [cursor])
          break if rows.empty?
          rows.each do |key, raw|
            cursor = key
            yield key, raw.b
          end
        end
        nil
      end

      def close
        @db.close if @db && !@db.closed?
      end
    end
    private_constant :SQLite

    # Compare raw bytes before parsing. Never allow a stale projection to
    # determine replay, access checks or the existence of an audit event.
    class Comparison
      attr_reader :vault_root

      def initialize(files, sql)
        @files, @sql, @vault_root = files, sql, files.vault_root
      end

      def each_audit
        return enum_for(__method__) unless block_given?
        check_stream(:each_audit) { |raw| yield raw }
      end

      def receipt(key)
        raw = @files.receipt(key)
        match!(raw == @sql.receipt(key))
        raw
      end

      def verify
        attempts = 0
        each_audit { attempts += 1 }
        receipts = 0
        check_stream(:each_receipt) { receipts += 1 }
        { "status" => "ok", "attempts" => attempts, "receipts" => receipts }.freeze
      end

      # Groups B-D stay file-backed.
      def events
        @files.events
      end

      def submissions
        @files.submissions
      end

      def proposal(kind, id)
        @files.proposal(kind, id)
      end

      def activity_usage
        @files.activity_usage
      end

      private

      def check_stream(method)
        rows = @sql.public_send(method)
        @files.public_send(method) do |*values|
          match!(rows.next_values == values)
          yield(*values)
        end
        begin
          rows.next
        rescue StopIteration
          return nil
        end
        match!(false)
      rescue StopIteration
        match!(false)
      end

      def match!(condition)
        raise Error, "runtime comparison mismatch" unless condition
      end
    end
    private_constant :Comparison

    def self.comparison?(reader)
      reader.is_a?(Comparison)
    end

    def self.with_comparison(vault_root:)
      begin
        require "sqlite3"
      rescue LoadError
        raise Error, "runtime comparison unavailable", cause: nil
      end
      StorageGate.read(vault_root) do
        files = reader(vault_root)
        sql = SQLite.new(files)
        begin
          comparison = Comparison.new(files, sql)
          return comparison.verify unless block_given?
          result = yield comparison
          comparison.verify
          result
        rescue SQLite3::Exception, SystemCallError, IOError, JSON::ParserError
          raise Error, "runtime comparison unavailable", cause: nil
        ensure
          sql.close
        end
      end
    end

    def self.compare(vault_root:)
      with_comparison(vault_root: vault_root)
    end
  end
end
