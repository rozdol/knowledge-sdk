# frozen_string_literal: true

require "openssl"
require "securerandom"
require_relative "journal_integrity"

module KnowledgeSDK
  # Experimental extension for single-row Dataset inserts. All SQL identifiers
  # for the extension are fixed. Keys and opt-in come only from the caller.
  class DatasetInsertLog
    TABLE = "sde_insert_commits_v1".freeze
    DDL = <<~SQL.strip.freeze
      CREATE TABLE sde_insert_commits_v1 (
        operation_id TEXT PRIMARY KEY NOT NULL,
        dataset_id TEXT NOT NULL,
        intent_id TEXT,
        row_id TEXT NOT NULL,
        activity_id TEXT NOT NULL UNIQUE,
        signature TEXT NOT NULL,
        UNIQUE (dataset_id, intent_id),
        UNIQUE (dataset_id, row_id)
      )
    SQL
    Error = StructuredDataset::ConsistencyError

    attr_reader :database

    def initialize(database:, vault_root:, key:)
      raise Error, "expected private insert log key" unless JournalIntegrity.valid?(key)

      raise Error, "missing dataset storage" unless database.path.file? && !database.path.symlink?
      @key = key.dup.freeze
      @database = database
      @scope = [TABLE, Pathname.new(vault_root).realpath.to_s, database.path.realpath.to_s].freeze
    end

    # Installation is deliberately separate from opening an Engine.
    def install!(operations: false)
      raise Error, "missing dataset storage" unless @database.path.file? && @database.available?

      connection = SQLite3::Database.new(@database.path.to_s, flags: SQLite3::Constants::Open::READWRITE)
      connection.results_as_hash = true
      @database.transaction(connection) do
        validate_catalog!(connection)
        if connection.get_first_value("SELECT 1 FROM sqlite_master WHERE name = ? COLLATE NOCASE", [TABLE])
          raise Error, "insert log name already in use"
        end
        connection.execute(DDL)
        connection.execute("INSERT INTO sde_insert_commits_v1 VALUES ('format', '', NULL, '', '', ?)", [sign([])])
        validate!(connection)
        DatasetOperations.new(self).install_on!(connection) if operations
      end
      true
    ensure
      connection&.close
    end

    def validate!(connection)
      validate_catalog!(connection)
      sql = connection.get_first_value("SELECT sql FROM sqlite_master WHERE type='table' AND name=?", [TABLE])
      triggers = connection.get_first_value("SELECT 1 FROM sqlite_master WHERE type='trigger' AND tbl_name=? COLLATE NOCASE", [TABLE])
      raise Error, "missing or incompatible insert log" unless sql == DDL && !triggers

      signature = connection.get_first_value("SELECT signature FROM sde_insert_commits_v1 WHERE operation_id='format'")
      raise Error, "insert log key or storage mismatch" unless signature == sign([])
    end

    def belongs_to?(root)
      @scope[1] == root.realpath.to_s
    end

    def committed_insert?(proof)
      fields = proof.fetch("result")
      raise Error, "insert storage mismatch" unless proof.fetch("binding") == sign(["recovery", fields])
      row, audit = proof.fetch("request")
      operation(fields.fetch(1), proof.fetch("table"), Hash[row], Hash[audit]).committed?(fields)
    end

    def operation(dataset_id, table, row, audit)
      Operation.new(self, @database, dataset_id, table, row, audit)
    end

    def sign(values)
      JournalIntegrity.tag(@key, JSON.generate([@scope, values]))
    end

    private

    def validate_catalog!(connection)
      raise Error, "expected Dataset v3" unless connection.get_first_value("PRAGMA user_version") == 3
      StructuredDataset::Reader::CATALOG.each do |table, required|
        columns = connection.execute("PRAGMA table_info(#{table})").map { |column| column.fetch("name") }
        raise Error, "invalid Dataset catalog" unless (required - columns).empty?
      end
      if connection.get_first_value("SELECT 1 FROM sde_datasets WHERE table_name=? COLLATE NOCASE", [TABLE])
        raise Error, "insert log name reserved by Dataset"
      end
    end

    class Operation
      def initialize(log, database, dataset, table, row, audit)
        @log = log
        @database = database
        @dataset = dataset
        @table_name = table
        @table = database.quote_identifier(table)
        @intent = audit["intent_id"]
        @request = [row.sort, audit.sort]
        @id = SecureRandom.uuid
      end

      def record(connection, row_id, activity_id)
        @log.validate!(connection)
        @result = [@id, @dataset, @intent, row_id, activity_id]
        connection.execute("INSERT INTO sde_insert_commits_v1 VALUES (?, ?, ?, ?, ?, ?)",
                           @result + [signature(connection, @result)])
      end

      def replay(connection, row_id)
        @log.validate!(connection)
        marker = connection.get_first_row(
          "SELECT * FROM sde_insert_commits_v1 WHERE dataset_id=? AND intent_id=?", [@dataset, @intent]
        )
        raise Error, "unverified previous insert" unless marker && marker["row_id"] == row_id

        @result = [marker["operation_id"], @dataset, @intent, row_id, marker["activity_id"]]
        verify!(connection, marker)
        marker["activity_id"]
      end

      def proof
        { "result" => @result, "request" => @request, "table" => @table_name,
          "binding" => @log.sign(["recovery", @result]) }
      end

      # A fresh snapshot resolves a lost acknowledgement or a pending receipt.
      def committed?(fields = @result)
        return false unless fields
        @result = fields
        @database.with_read_connection do |connection|
          @log.validate!(connection)
          registration = @database.dataset(connection, @dataset)
          raise Error, "insert registration mismatch" unless registration && registration["table_name"] == @table_name
          marker = connection.get_first_row("SELECT * FROM sde_insert_commits_v1 WHERE operation_id=?", [@result.first])
          unless marker
            row = connection.get_first_value("SELECT 1 FROM #{@table} WHERE row_id=? OR intent_id=?", [fields[3], @intent])
            activity = connection.get_first_value("SELECT 1 FROM sde_activity WHERE activity_id=?", [fields[4]])
            raise Error, "missing insert marker with surviving evidence" if row || activity
            next false
          end
          verify!(connection, marker)
          true
        end
      end

      private

      def verify!(connection, marker)
        fields = marker.values_at("operation_id", "dataset_id", "intent_id", "row_id", "activity_id")
        raise Error, "insert decision mismatch" unless fields == @result && marker["signature"] == signature(connection, fields)
      end

      def signature(connection, fields)
        row = connection.get_first_row("SELECT * FROM #{@table} WHERE row_id=?", [fields[3]])
        activity = connection.get_first_row(
          "SELECT * FROM sde_activity WHERE activity_id=? AND dataset_id=? AND row_id=? AND action='insert'",
          [fields[4], @dataset, fields[3]]
        )
        raise Error, "incomplete insert result" unless row && activity && row["intent_id"] == @intent

        @log.sign([fields, @request, attributes(row), attributes(activity)])
      end

      def attributes(record)
        record.select { |key, _| key.is_a?(String) }.sort
      end
    end
  end
end
