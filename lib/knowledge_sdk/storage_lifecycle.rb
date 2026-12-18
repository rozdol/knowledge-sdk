# frozen_string_literal: true

module KnowledgeSDK
  class Storage
    # Opt-in, existing Dataset v3 only. Never copy a backup over newer data.
    def apply(directory, expected:, backup:, manifest:)
      StorageGate.write(@root) do
        ensure_idle!
        check = verify(backup, expected: manifest)
        inventory = source_inventory
        archived = JSON.parse(external_destination(backup).join("manifest.json").read)
        unless digest(inventory) == expected && inventory.all? { |key, value| archived[key] == value } &&
               inventory.dig("sqlite", "version") == 3 && status["status"] == "ok"
          raise Error, "current storage does not match the reviewed v3 snapshot"
        end
        state = external_destination(directory)
        snapshot = external_destination(backup)
        raise Error, "state must be new and outside backup" if state.exist? || state.ascend.include?(snapshot)
        check_space!(state.dirname, estimate(inventory))
        Dir.mkdir(state, 0o700)
        data = { "source" => binding_hash, "migration_id" => check.fetch("migration_id"),
                 "manifest_sha256" => manifest, "plan_sha256" => expected,
                 "mode" => "installing" }.merge(integrity_settings)
        data["postflight_backup"] = snapshot.to_s if is_a?(Storage::Pilot)
        save_state(state, data)
        database = StructuredDataset::Database.new(vault_root: @root, path: @path)
        log = DatasetInsertLog.new(database: database, vault_root: @root, key: derive(data, "dataset"))
        log.install!(operations: true)
        finish_install(state, data)
      end
    rescue SystemCallError, StructuredDataset::Error, JSON::ParserError
      raise Error, "storage installation incomplete"
    end

    def session(directory, event_bus: nil)
      state, data = load_state(directory)
      raise Error, "storage session disabled" unless data["mode"] == "ready"
      writer = StructuredDataset::Engine.new(vault_root: @root, database_path: @path, insert_commit_key: derive(data, "dataset"))
      DatasetSession.new(vault_root: @root, writer: writer, directory: state, key: derive(data, "journal"),
                         outbox: queue(state, data, event_bus), enabled: -> { load_state(state).last["mode"] == "ready" })
    end

    def recover(directory)
      state, data = load_state(directory)
      resume_install(state) if data["mode"] == "installing"
      coordinator = session(state)
      coordinator.recover!
      { "status" => "ok", "migration_id" => data["migration_id"], "pending_events" => pending_count(coordinator.outbox) }
    rescue SystemCallError, StructuredDataset::Error, KnowledgeGraph::Error
      raise Error, "recovery requires review"
    end

    def rollback(directory, expected: nil, latest_manifest: nil)
      StorageGate.write(@root) do
        state, data = load_state(directory)
        ensure_idle!
        raise Error, "incomplete installation" unless data["mode"] == "ready"
        raise Error, "changed since latest snapshot" if expected && digest(source_inventory) != expected
        coordinator = session(state)
        raise Error, "outstanding events" unless pending_count(coordinator.outbox).zero?
        DatasetOperations.new(coordinator.writer.insert_log).verify_history!(@root, coordinator.graph.audit_log, coordinator.outbox)
        raise Error, "unresolved storage issues" unless status["status"] == "ok"
        raise Error, "pending journal" if state.join("#{Digest::SHA256.hexdigest(@root.to_s)}.journal").exist?
        data["latest_manifest_sha256"] = latest_manifest if latest_manifest
        save_state(state, data.merge("mode" => "legacy"))
        { "status" => "ok", "migration_id" => data["migration_id"], "mode" => "legacy" }
      end
    rescue StructuredDataset::Error, KnowledgeGraph::Error, SystemCallError
      raise Error, "cannot verify storage history"
    end

    private

    # Finish only the schema change. No session recovery, outbox delivery
    # or index synchronization is required to resume a local installation.
    def resume_install(directory)
      StorageGate.write(@root) do
        state, data = load_state(directory)
        raise Error, "installation state changed" unless data["mode"] == "installing"
        ensure_idle!
        db = StructuredDataset::Database.new(vault_root: @root, path: @path)
        log = DatasetInsertLog.new(database: db, vault_root: @root, key: derive(data, "dataset"))
        missing = db.with_read_connection do |c|
          c.get_first_value("SELECT COUNT(*) FROM sqlite_master WHERE name COLLATE NOCASE IN " \
                            "('sde_insert_commits_v1','sde_operation_commits_v1')").zero?
        end
        if missing
          raise Error, "source changed during installation" unless digest(source_inventory) == data.fetch("plan_sha256")
          log.install!(operations: true)
        end
        db.with_read_connection { |c| DatasetOperations.new(log).validate!(c) }
        finish_install(state, data)
      end
    end

    # Called only under the exclusive Vault lock, including crash recovery.
    def finish_install(state, data)
      result = { "status" => "ok", "migration_id" => data["migration_id"], "mode" => "ready" }
      if data.key?("postflight_backup") || is_a?(Storage::Pilot)
        raise Error, "pilot recovery required" unless is_a?(Storage::Pilot) && data["postflight_backup"]
        result = validate_candidate(state, data.fetch("postflight_backup"), data.fetch("manifest_sha256"))
        data = data.merge("postflight" => data.fetch("manifest_sha256"))
      end
      save_state(state, data.merge("mode" => "ready"))
      result
    end

    def pending_count(outbox)
      outbox.status.count { |entry| !entry["sequence"] || entry["delivery"].values.any? { |s| s != "delivered" } }
    end

    def queue(state, data, bus)
      bus ||= KnowledgeOrchestration::EventBus.new(
        vault_root: @root, store: KnowledgeOrchestration::EventStore.new(vault_root: @root)
      )
      DatasetOutbox.new(vault_root: @root, directory: state, key: derive(data, "outbox"), event_bus: bus)
    end

    def ensure_idle!
      marker = StorageGate.marker(@root)
      raise StorageGate::Unavailable if marker.exist? || marker.symlink?
    end

    def integrity_settings
      { "secret" => SecureRandom.hex(32) }
    end

    def valid_integrity?(data)
      !data.key?("integrity") && /\A[0-9a-f]{64}\z/.match?(data.fetch("secret"))
    end

    def derive(data, label)
      OpenSSL::HMAC.digest("SHA256", data.fetch("secret"), "storage-v1/#{label}")
    end

    def save_state(state, data)
      KnowledgeOrchestration::AtomicFile.write_json(state.join("state.json"), data)
      File.open(state, &:fsync)
      File.open(state.dirname, &:fsync)
    end

    def load_state(directory)
      state = external_destination(directory)
      file = state.join("state.json")
      unless state.directory? && file.file? && [state, file].all? { |p| !p.symlink? && p.stat.uid == Process.euid && (p.stat.mode & 0o077).zero? }
        raise Error, "private external storage state required"
      end
      data = JSON.parse(file.read)
      raise Error, "wrong storage state" unless data["source"] == binding_hash && valid_integrity?(data)
      if data["mode"] == "ready" && (data.key?("postflight_backup") || is_a?(Storage::Pilot))
        raise Error, "unverified pilot" unless data["postflight_backup"] && data["postflight"] &&
          data["postflight"] == data.fetch("manifest_sha256")
      end
      [state, data]
    rescue SystemCallError, KeyError, JSON::ParserError
      raise Error, "invalid storage state"
    end
  end
end
