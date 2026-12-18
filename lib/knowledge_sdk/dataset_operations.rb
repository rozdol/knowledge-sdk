# frozen_string_literal: true

module KnowledgeSDK
  # Versioned independently of the v3 business catalog and single-insert log.
  class DatasetOperations
    DDL = <<~SQL.strip.freeze
      CREATE TABLE sde_operation_commits_v1 (
        operation_id TEXT PRIMARY KEY NOT NULL,
        fingerprint TEXT UNIQUE NOT NULL,
        receipt_tag TEXT NOT NULL,
        event_id TEXT UNIQUE,
        signature TEXT NOT NULL
      )
    SQL
    Error = StructuredDataset::ConsistencyError

    def initialize(log)
      @log = log
      @db = log.database
    end

    def install!
      @db.with_connection do |c|
        @db.transaction(c) do
          install_on!(c)
        end
      end
      true
    end

    def install_on!(c)
      @log.validate!(c)
      name = "sde_operation_commits_v1"
      if c.get_first_value("SELECT 1 FROM sqlite_master WHERE name=? COLLATE NOCASE", [name]) ||
         c.get_first_value("SELECT 1 FROM sde_datasets WHERE table_name=? COLLATE NOCASE", [name])
        raise Error, "operation log name in use"
      end
      c.execute(DDL)
      c.execute("INSERT INTO sde_operation_commits_v1 VALUES ('format','format','format',NULL,?)", [@log.sign(["operations-v1"])])
      validate!(c)
    end

    def validate!(c)
      @log.validate!(c)
      sql = c.get_first_value("SELECT sql FROM sqlite_master WHERE name='sde_operation_commits_v1'")
      trigger = c.get_first_value("SELECT 1 FROM sqlite_master WHERE type='trigger' AND tbl_name='sde_operation_commits_v1' COLLATE NOCASE")
      raise Error, "invalid operation log" unless sql == DDL && !trigger
      tag = c.get_first_value("SELECT signature FROM sde_operation_commits_v1 WHERE operation_id='format'")
      raise Error, "operation log binding mismatch" unless tag == @log.sign(["operations-v1"])
    end

    # Whole-catalog checks are deliberate for the isolated migration rehearsal.
    def digest(c)
      sum = Digest::SHA256.new
      tables = %w[sde_datasets sde_schema_versions sde_activity sde_insert_commits_v1]
      tables.concat(@db.datasets(c).map { |record| record.fetch("table_name") })
      tables.sort.each do |name|
        table = @db.quote_identifier(name)
        sum << JSON.generate([name, c.get_first_value("SELECT sql FROM sqlite_master WHERE name=?", [name])])
        c.execute("SELECT * FROM #{table} ORDER BY rowid") do |row|
          sum << JSON.generate(row.select { |k, _| k.is_a?(String) }.sort)
        end
      end
      sum.hexdigest
    end

    def verify_receipt!(fingerprint, raw, required:)
      @db.with_read_connection do |c|
        validate!(c)
        row = c.get_first_row("SELECT receipt_tag, event_id FROM sde_operation_commits_v1 WHERE fingerprint=?", [fingerprint])
        next unless row || required
        raise Error, "operation receipt mismatch" unless row && row["receipt_tag"] == receipt_tag(fingerprint, raw, row["event_id"])
      end
    end

    def receipt_tag(fingerprint, raw, event_id)
      @log.sign(["receipt-v1", fingerprint, event_id, Digest::SHA256.hexdigest(raw)])
    end

    def self.activity_matches?(connection, raw)
      result = JSON.parse(raw).fetch("result").fetch("value")
      return true unless result.is_a?(Hash) && result["dataset_activity_id"]

      row = connection.get_first_row("SELECT dataset_id,row_id FROM sde_activity WHERE activity_id=?",
                                     [result.fetch("dataset_activity_id")])
      row && %w[dataset_id row_id].all? { |key| !result[key] || row[key] == result[key] }
    rescue JSON::ParserError, KeyError, TypeError
      false
    end

    def verify_history!(root, audit, outbox)
      successes = audit.events.select { |e| e["result"] == "success" }.group_by { |e| e["fingerprint"] }
      expected = []
      @db.with_read_connection do |c|
        validate!(c)
        c.execute("SELECT * FROM sde_operation_commits_v1 WHERE operation_id != 'format'") do |row|
          fp = row.fetch("fingerprint")
          raise Error, "invalid receipt key" unless /\A[a-f0-9]{64}\z/.match?(fp) && successes.key?(fp)
          raw = Runtime.reader(root).receipt(fp)
          unless raw && row["receipt_tag"] == receipt_tag(fp, raw, row["event_id"])
            raise Error, "missing or altered operation receipt"
          end
          raise Error, "operation activity mismatch" unless DatasetOperations.activity_matches?(c, raw)
          expected << row["event_id"] if row["event_id"]
        end
      end
      outbox.verify_history!(expected)
    end

    def run(transaction, fingerprint, intent, notify)
      intent_id = intent.intent_id
      @db.with_connection do |c|
        @db.with_commit_observer(notify) do
          @db.transaction(c, decision: self) do
            validate!(c)
            before = digest(c)
            @id = @log.sign(["operation-v1", intent.intent_type, intent_id || fingerprint])
            if c.get_first_value("SELECT 1 FROM sde_operation_commits_v1 WHERE fingerprint=? OR operation_id=?", [fingerprint, @id])
              raise Error, "operation ID reused or receipt missing"
            end
            @db.pin_operation(c, transaction) do |unit|
              result = yield
              change = unit[:change]
              @proof = {
                "result" => [@id, change && change["dataset_id"], intent_id, change && change["row_id"]],
                "fingerprint" => fingerprint, "before" => before, "after" => digest(c),
                "change" => change, "registration" => unit[:registration]
              }
              raw = transaction.read("#{KnowledgeSDK::RUNTIME_PATH}/receipts/#{fingerprint}.json")
              @proof["event_id"] = KnowledgeOrchestration::Stable.id("event", "dataset-insert", @id) if change
              @proof["receipt_tag"] = receipt_tag(fingerprint, raw, @proof["event_id"])
              signature = @log.sign(["decision-v1", @proof])
              c.execute("INSERT INTO sde_operation_commits_v1 VALUES (?, ?, ?, ?, ?)",
                        [@id, fingerprint, @proof["receipt_tag"], @proof["event_id"], signature])
              @proof["signature"] = signature
              transaction.prepare_operation(@proof)
              result
            end
          end
        end
      end
    end

    def committed?(proof = @proof)
      raise Error, "missing operation proof" unless proof
      signature = @log.sign(["decision-v1", proof.reject { |key, _| key == "signature" }])
      raise Error, "operation proof mismatch" unless signature == proof.fetch("signature")
      @db.with_read_connection do |c|
        validate!(c)
        row = c.get_first_row("SELECT * FROM sde_operation_commits_v1 WHERE operation_id=? OR fingerprint=?",
                              [proof.fetch("result").first, proof.fetch("fingerprint")])
        if row
          unless row["event_id"] == proof["event_id"] && row["signature"] == signature && row["receipt_tag"] == proof["receipt_tag"] && row["operation_id"] == proof["result"].first &&
                 row["fingerprint"] == proof["fingerprint"] && digest(c) == proof["after"]
            raise Error, "operation evidence mismatch"
          end
          true
        else
          raise Error, "inconclusive operation rollback" unless digest(c) == proof["before"]
          false
        end
      end
    end
  end

  # Internal administrative Intent. It is intentionally absent from IntentFactory,
  # proposal manifests, CLI and agent capabilities.
  class DatasetCommand < KnowledgeGraph::Intent
    field :action
    field :arguments
    field :options
  end

  class DatasetSession
    ACTIONS = %w[create insert replace update delete migrate migrate_medication_schedules
                 evolve update_matching_ids import_rows].freeze
    attr_reader :graph, :writer, :outbox

    def initialize(vault_root:, writer:, directory:, key:, outbox: nil, enabled: nil)
      @outbox = outbox
      @writer = writer
      raise Error, "signed writer required" unless writer.operation_ready?
      @factory = FileJournal.new(directory: directory, key: key, insert_log: writer.insert_log,
                                 outbox: outbox, operations: true, enabled: enabled)
      @root = vault_root
      @graph = KnowledgeGraph::Engine.new(vault_root: vault_root, transaction_factory: @factory)
      @graph.register(DatasetCommand) do |intent, context|
        raise Error, "unsupported administrative operation" unless ACTIONS.include?(intent.action)
        context.transaction.coordinate_operation(@writer)
        context.defer do
          options = intent.options.transform_keys(&:to_sym)
          value = if options.empty?
                    @writer.public_send(intent.action, *intent.arguments)
                  else
                    @writer.public_send(intent.action, *intent.arguments, **options)
                  end
          KnowledgeGraph::Result.new(intent_type: intent.intent_type, value: value,
                                     entity_ids: Array(value["dataset_id"]), replayed: !!value["replayed"])
        end
      end
    end

    def recover!
      @factory.call(@root).with_file_recovery(@graph.audit_log) { true }
      GraphIndex.after_commit(@root, [])
      true
    end

    def import(reference, path:, operation_id:, format: nil, provenance: {})
      rows, source = StructuredDataset::ImportExport.new(engine: @writer).parse_import(path, format, provenance)
      execute(:import_rows, reference, rows, source, operation_id: operation_id)
    end

    def execute(action, *arguments, operation_id:, **options)
      raise Error, "stable operation ID required" if operation_id.to_s.strip.empty?
      @graph.execute(DatasetCommand.new(action: action.to_s, arguments: arguments,
                                        options: options, intent_id: operation_id.to_s))
    end
  end
end
