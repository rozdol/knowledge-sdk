# frozen_string_literal: true

require "openssl"

module KnowledgeSDK
  # Explicit administrative migration. Ownership is recorded in the same SQL
  # transaction as the indexes. Never infer ownership from an index name.
  class HistoryIndexes
    Error = StructuredDataset::MigrationError
    DDL = "CREATE TABLE sde_history_indexes_v1 (payload TEXT NOT NULL, signature TEXT NOT NULL)".freeze
    FINANCE = %w[owner_id row_id].freeze
    HEALTH = %w[subject_id analyte test_date row_id].freeze

    def initialize(database:, key:)
      raise Error, "private index key required" unless key.is_a?(String) && key.bytesize >= 32
      @database = database
      @root = Pathname.new(database.vault_root).realpath
      @key = key.dup.freeze
    end

    def install!
      migrate do |db|
        raise Error, "index register already exists" if object(db, "sde_history_indexes_v1")
        indexes = definitions(db)
        raise Error, "no supported history tables" if indexes.empty?
        indexes.each do |name, sql|
          raise Error, "index name already in use" if object(db, name)
          db.execute(sql)
        end
        db.execute(DDL)
        payload = JSON.generate([db.get_first_value("PRAGMA schema_version"), indexes])
        db.execute("INSERT INTO sde_history_indexes_v1 VALUES (?, ?)", [payload, sign(payload)])
        indexes.keys
      end
    end

    def rollback!
      migrate do |db|
        raise Error, "unrecognized index register" unless object(db, "sde_history_indexes_v1") == DDL
        records = db.execute("SELECT payload, signature FROM sde_history_indexes_v1")
        data = records.first
        raise Error, "invalid index ownership" unless records.size == 1 && data["signature"] == sign(data["payload"])
        version, indexes = JSON.parse(data["payload"])
        unless db.get_first_value("PRAGMA schema_version") == version && indexes == definitions(db) &&
               indexes.all? { |name, sql| object(db, name) == sql }
          raise Error, "index definitions changed"
        end
        indexes.each_key { |name| db.execute("DROP INDEX #{@database.quote_identifier(name)}") }
        db.execute("DROP TABLE sde_history_indexes_v1")
        indexes.keys
      end
    end

    private

    def sign(payload)
      scope = ["history-index-v1", @root.to_s, @database.path.realpath.to_s, payload]
      OpenSSL::HMAC.hexdigest("SHA256", @key, JSON.generate(scope))
    end

    def object(db, name)
      db.get_first_value("SELECT sql FROM sqlite_master WHERE name=? COLLATE NOCASE", [name])
    end

    def definitions(db)
      @database.datasets(db).each_with_object({}) do |record, indexes|
        schema = StructuredDataset::Definition.from_h(JSON.parse(record.fetch("schema_json")))
        logical = schema.columns.map { |col| [col.name, col.type] }.to_h
        fields = if %w[finance_events finance_observations].include?(schema.slug) && logical["owner_id"] == "TEXT"
                   FINANCE
                 elsif logical.values_at("subject_id", "analyte", "test_date") == %w[TEXT TEXT DATE]
                   HEALTH
                 end
        next unless fields
        table = @database.quote_identifier(record.fetch("table_name"))
        physical = db.execute("PRAGMA table_info(#{table})").map { |r| [r["name"], r["type"]] }.to_h
        valid = db.get_first_value("SELECT type FROM sqlite_master WHERE name=?", [record["table_name"]]) == "table"
        raise Error, "incompatible history table" unless valid && fields.all? { |field| physical[field] == "TEXT" }
        name = "idx_sdk_history_#{Digest::SHA256.hexdigest(table)[0, 20]}"
        columns = fields.map { |field| @database.quote_identifier(field) }.join(", ")
        indexes[name] = "CREATE INDEX #{@database.quote_identifier(name)} ON #{table} (#{columns})"
      end
    end

    def migrate
      StorageGate.write(@root) do
        pending = StorageGate.marker(@root)
        raise StorageGate::Unavailable if pending.exist? || pending.symlink?
        raise Error, "existing database required" unless @database.path.file? && !@database.path.symlink? && @database.available?
        db = SQLite3::Database.new(@database.path.to_s, flags: SQLite3::Constants::Open::READWRITE)
        begin
          db.results_as_hash = true
          @database.transaction(db) do
            raise Error, "Dataset v3 required" unless db.get_first_value("PRAGMA user_version") == 3
            yield db
          end
        ensure
          db.close
        end
      end
    end
  end
end
