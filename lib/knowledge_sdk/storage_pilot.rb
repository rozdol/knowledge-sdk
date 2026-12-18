# frozen_string_literal: true

module KnowledgeSDK
  class Storage
    # Offline Dataset v3 only. Runtime cutover is a separate operator decision.
    class Pilot < Storage
      LOGS = %w[sde_insert_commits_v1 sde_operation_commits_v1].freeze

      def preflight
        StorageGate.read(@root) do
          verify_history!
          report = plan
          summary = source_inventory
          raise Error, "unstable source" unless digest(summary) == report.fetch("plan_sha256")
          raise Error, "review required" unless report["status"] == "ok" && report["sqlite"] == 3
          raise Error, "separate runtime migration required" if summary["group_a"]
          raise Error, "existing journal schema" unless (summary.fetch("sqlite").fetch("tables").keys & LOGS).empty?
          report.slice("plan_sha256", "files", "bytes", "estimated_backup_bytes", "sqlite", "status")
        end
      end

      def snapshot(destination, expected:, writers_stopped:)
        offline!(writers_stopped)
        StorageGate.read(@root) do
          raise Error, "preflight changed" unless preflight.fetch("plan_sha256") == expected
          backup(destination, expected: expected)
        end
      end

      def migrate(state, expected:, backup:, manifest:, writers_stopped:)
        offline!(writers_stopped)
        raise Error, "preflight changed" unless preflight.fetch("plan_sha256") == expected

        apply(state, expected: expected, backup: backup, manifest: manifest)
      end

      # Before admitting writers, compare every pre-existing table and file.
      def postflight(state, backup:, manifest:)
        StorageGate.read(@root) do
          raise Error, "pilot not ready" unless load_state(state).last["mode"] == "ready"
          validate_candidate(state, backup, manifest)
        end
      end

      def validate_candidate(state, backup, manifest)
        verified = verify(backup, expected: manifest)
        _, installed = load_state(state)
        unless %w[installing ready].include?(installed["mode"]) && installed["manifest_sha256"] == manifest &&
               installed["migration_id"] == verified["migration_id"]
          raise Error, "state mismatch"
        end
        raw = external_destination(backup).join("manifest.json").binread
        raise Error, "manifest changed" unless Digest::SHA256.hexdigest(raw) == manifest
        original = JSON.parse(raw)
        verify_history!
        current = source_inventory
        schema = StructuredDataset::Database.new(vault_root: @root, path: @path).with_read_connection do |db|
          rows = db.execute("SELECT type,name,tbl_name,sql FROM sqlite_master ORDER BY type,name")
          rows.reject do |r|
            LOGS.include?(r["tbl_name"]) && (r["type"] == "table" || (r["type"] == "index" && r["sql"].nil?))
          end.map { |r| r.values_at("type", "name", "sql") }
        end
        raise Error, "schema drift" unless digest(schema) == original.fetch("sqlite").fetch("schema_sha256")
        tables = current.fetch("sqlite").fetch("tables")
        before = original.fetch("sqlite").fetch("tables")
        unless (tables.keys - before.keys).sort == LOGS && tables.reject { |k, _| LOGS.include?(k) } == before &&
               current["files"] == original["files"] && status["status"] == "ok"
          raise Error, "postflight mismatch"
        end
        db = StructuredDataset::Database.new(vault_root: @root, path: @path)
        log = DatasetInsertLog.new(database: db, vault_root: @root, key: derive(installed, "dataset"))
        log.database.with_read_connection { |db| DatasetOperations.new(log).validate!(db) }
        verified.merge("mode" => "ready", "tables_verified" => before.size)
      end
      private :validate_candidate

      # The bounded operator only appends rows. Preserve every original row,
      # receipt and document. Derived caches can be invalidated by delivery.
      def verify_append_only!(backup, expected:)
        StorageGate.read(@root) do
          file = external_destination(backup).join("manifest.json")
          raw = file.binread
          raise Error, "manifest changed" unless Digest::SHA256.hexdigest(raw) == expected
          manifest = JSON.parse(raw)
          raise Error, "wrong Vault" unless manifest["source"] == binding_hash
          manifest.fetch("files").each do |name, meta|
            next if name.start_with?("vault/.knowledge/runtime/orchestration/cache/")
            path = name == "config.yml" ? Pathname.new(KnowledgeSDK.config_path) : @root.join(name.delete_prefix("vault/"))
            raise Error, "file missing" unless regular?(path) && path.realpath == path
            append = %w[vault/.knowledge/runtime/audit.jsonl vault/.knowledge/runtime/orchestration/events.jsonl].include?(name)
            raise Error, "file length changed" unless append ? path.size >= meta.fetch("bytes") : path.size == meta.fetch("bytes")
            bytes = File.binread(path, meta.fetch("bytes"))
            raise Error, "original content changed" unless Digest::SHA256.hexdigest(bytes) == meta.fetch("sha256")
          end
          StructuredDataset::Database.new(vault_root: @root, path: @path).with_read_connection do |db|
            manifest.fetch("sqlite").fetch("tables").each do |name, baseline|
              limit = baseline.fetch("rows") if %w[sde_activity sde_datasets sde_schema_versions].include?(name)
              raise Error, "original rows changed" unless table_summary(db, name, limit) == baseline
            end
          end
          true
        end
      end

      # Pin a verified snapshot of the latest data. Never overwrite later writes.
      def return_to_legacy(state, latest:, writers_stopped:)
        offline!(writers_stopped)
        expected = nil
        snapshot = StorageGate.read(@root) do
          session(state)
          raise Error, "runtime rollback required first" if Runtime::Authority.new(@root).active
          verify_history!
          reviewed = plan
          raise Error, "review required" unless reviewed["status"] == "ok"
          expected = reviewed.fetch("plan_sha256")
          backup(latest, expected: expected)
        end
        report = rollback(state, expected: expected, latest_manifest: snapshot.fetch("manifest_sha256"))
        raise Error, "verify latest backup" unless status["status"] == "ok"
        report.merge("latest_manifest_sha256" => snapshot.fetch("manifest_sha256"))
      end

      private

      def verify_history!
        files = Runtime::Files.new(vault_root: @root)
        history = Runtime::HistoryCheck.new
        files.each_audit { |row| history.event(JSON.parse(row)) }
        files.each_receipt { |key, raw| history.receipt(key, JSON.parse(raw)) }
        history.complete!
      rescue JSON::ParserError, TypeError, KeyError
        raise Error, "invalid runtime history", cause: nil
      end

      def offline!(confirmed)
        raise Error, "stop all writers before proceeding" unless confirmed.equal?(true)
      end
    end
  end
end
