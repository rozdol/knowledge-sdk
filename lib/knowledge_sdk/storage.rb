# frozen_string_literal: true

require "json"
require "digest"

module KnowledgeSDK
  # Administrative diagnostics. Never call Engine or publish events on inspection.
  class Storage
    def initialize(vault_root:, database_path: KnowledgeSDK.dataset_path(vault_root))
      @root = Pathname.new(vault_root).realpath
      @path = canonical_path(database_path)
      raise Error, "unsafe database path" if @path.symlink? || (@path.exist? && !@path.file?)
      @runtime = @root.join(RUNTIME_PATH)
      @history = Runtime.reader(@root)
    end

    def status
      issues = Hash.new(0)
      registrations = StructuredDataset::Registry.new(vault_root: @root).all.map do |record|
        [record.id, record.data["storage_table"]]
      end
      availability = StructuredDataset::Reader.new(vault_root: @root, database_path: @path).availability
      if availability["status"] == "ready"
        database = StructuredDataset::Database.new(vault_root: @root, path: @path)
        database.with_read_connection do |connection|
          catalog = database.datasets(connection).map { |r| [r["dataset_id"], r["table_name"]] }
          issues["registration_without_table"] = (registrations - catalog).size
          issues["table_without_registration"] = (catalog - registrations).size
          check_rows(connection, database, catalog, issues)
        end
      elsif availability["code"] == "dataset_storage_missing" && !@path.exist?
        issues["registration_without_table"] = registrations.size
      else
        issues[availability.fetch("code")] += 1
      end
      issues.delete_if { |_, count| count.zero? }
      { "format" => 1, "sdk_version" => VERSION, "dataset" => availability,
        "registrations" => registrations.size, "issues" => issues,
        "status" => issues.empty? ? "ok" : "review" }
    rescue KnowledgeGraph::Error, StructuredDataset::Error, SystemCallError, JSON::ParserError,
           TypeError, KeyError, ArgumentError
      raise Error, "storage inspection incomplete"
    end

    protected

    def snapshot_status(reader)
      @history = reader
      status
    end

    private

    # Resolve existing ancestors even when the Dataset has never been initialized.
    def canonical_path(path)
      candidate = Pathname.new(path).expand_path
      parent = candidate.dirname
      parent = parent.dirname until parent.exist?
      parent.realpath.join(candidate.relative_path_from(parent))
    rescue SystemCallError
      raise Error, "unavailable storage path"
    end

    def check_rows(connection, database, catalog, issues)
      audit, parents = audit_index(connection, issues)
      catalog.each do |dataset_id, name|
        table = database.quote_identifier(name)
        imports = connection.execute(
          "SELECT proposal_id, approval_id, activity_id FROM sde_activity WHERE dataset_id = ? AND action = 'import'",
          [dataset_id]
        ).group_by { |item| item.values_at("proposal_id", "approval_id") }
        sql = <<~SQL
          SELECT r.row_id, r.intent_id, r.approval_id, r.proposal_id, a.row_id AS activity_row
          FROM #{table} r LEFT JOIN (
            SELECT DISTINCT row_id FROM sde_activity
            WHERE dataset_id = ? AND action IN ('insert', 'update')
          ) a ON a.row_id = r.row_id
        SQL
        connection.execute(sql, [dataset_id]) do |row|
          batches = imports[row.values_at("proposal_id", "approval_id")] || []
          issues["missing_activity"] += 1 unless row["activity_row"] || !batches.empty?
          parent = parents[row["intent_id"]]
          id = parent || row["intent_id"]
          next unless id
          unless audit.key?(id)
            # Administrative inserts need no Engine receipt. An approved child
            # row may also belong to a batch, so report uncertainty only.
            issues["unmatched_approved_intent"] += 1 if row["approval_id"] && row["proposal_id"]
            next
          end

          fingerprints = audit.fetch(id)
          if fingerprints.size != 1
            issues["ambiguous_intent"] += 1
            next
          end
          fingerprint, success = fingerprints.first
          issues["missing_success_audit"] += 1 unless success
          raw = @history.receipt(fingerprint)
          unless raw
            issues["missing_receipt"] += 1
            next
          end
          receipt = JSON.parse(raw)
          valid = receipt.is_a?(Hash) && receipt["fingerprint"] == fingerprint &&
                  receipt.dig("intent", "params", "intent_id") == id &&
                  receipt.dig("result", "value", "dataset_id") == dataset_id
          if parent
            activity = receipt.dig("result", "value", "dataset_activity_id") if valid
            valid &&= batches.any? { |batch| batch["activity_id"] == activity }
          else
            valid &&= receipt.dig("result", "value", "row_id") == row["row_id"]
          end
          issues["receipt_mismatch"] += 1 unless valid
        end
      end
    end

    def audit_index(connection, issues)
      commands = {}
      file = @runtime.join("audit.jsonl")
      raise Error, "unsafe runtime path" if file.symlink? || @runtime.symlink? || @runtime.dirname.symlink?


      index = {}
      parents = {}
      @history.each_audit do |line|
        event = JSON.parse(line)
        raise Error, "invalid audit event" unless event.is_a?(Hash)
        if event["intent_type"] == "DatasetCommand" && event["result"] == "success"
          key = event.fetch("fingerprint")
          unless commands.key?(key)
            raw = @history.receipt(key)
            issues["missing_activity"] += 1 unless raw && DatasetOperations.activity_matches?(connection, raw)
            commands[key] = true
          end
        end
        id = event.dig("intent", "params", "intent_id")
        next unless id

        fingerprint = event.fetch("fingerprint")
        raise Error, "invalid audit fingerprint" unless /\A[0-9a-f]{64}\z/.match?(fingerprint)

        (index[id] ||= {})[fingerprint] ||= event["result"] == "success"
        next unless event["intent_type"] == "AppendFinanceRows"

        params = event.dig("intent", "params")
        key = params["dataset"] == "finance_events" ? "deduplication_key" : "observation_key"
        Array(params["rows"]).each do |row|
          next unless row.is_a?(Hash) && row[key]
          child = KnowledgeExtraction::Support.stable_id("intent", id, row[key])
          parents[child] = id
        end
      end
      [index, parents]
    end
  end
end
