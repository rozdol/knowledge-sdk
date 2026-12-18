# frozen_string_literal: true

require "find"
require "fileutils"
require "securerandom"
require "tmpdir"
require "time"
require "open3"

module KnowledgeSDK
  class Storage
    # Inspect a quiescent Vault. Keep path names and content digests out of reports.
    def plan
      report = status
      inventory = source_inventory
      report.merge("estimated_backup_bytes" => estimate(inventory),
                   "files" => inventory["files"].size, "bytes" => inventory["files"].values.sum { |f| f["bytes"] },
                   "plan_sha256" => digest(inventory), "sqlite" => inventory["sqlite"] && inventory["sqlite"]["version"])
    rescue SystemCallError, StructuredDataset::Error
      raise Error, "cannot inspect storage source"
    end

    def backup(destination, expected:)
      before = source_inventory
      raise Error, "source changed since plan" unless digest(before) == expected

      target = external_destination(destination)
      check_space!(target.dirname, estimate(before))
      Dir.mkdir(target, 0o700)
      copy_files(before, target)
      copy_database(target.join("dataset.sqlite3")) if before["sqlite"]
      raise Error, "source changed during backup" unless source_inventory == before

      manifest = before.merge("diagnostics" => status, "migration_id" => SecureRandom.uuid, "format" => 1,
                              "created_at" => Time.now.utc.iso8601, "changes" => [], "phase" => "snapshot")
      if before["group_a"]
        archived = target.join("vault")
        retained = @root.join(RUNTIME_PATH, "group-a.previous")
        Find.find(retained.to_s, ignore_error: false) do |entry|
          path = Pathname.new(entry)
          raise Error, "unsafe retained generation" if path.symlink?
          FileUtils.mkdir_p(archived.join(path.relative_path_from(@root)), mode: 0o700) if path.directory?
        end
        manifest["previous_sha256"] = Runtime::Migration.new(vault_root: archived).previous_digest
      end
      manifest["checkpoint"] = checkpoint(before.fetch("files"))
      manifest["snapshot_sha256"] = sha(target.join("dataset.sqlite3")) if before["sqlite"]
      file = target.join("manifest.json")
      File.open(file, "wx", 0o600) { |io| io.write(JSON.generate(manifest)); io.fsync }
      Find.find(target.to_s).select { |path| File.directory?(path) }.reverse_each { |path| File.open(path, &:fsync) }
      File.open(target.dirname, &:fsync)
      verify(target, expected: sha(file))
    rescue SystemCallError, StructuredDataset::Error
      raise Error, "backup incomplete"
    end

    def verify(destination, expected:)
      target = external_destination(destination)
      file = target.join("manifest.json")
      raise Error, "manifest mismatch" unless regular?(file) && sha(file) == expected

      manifest = JSON.parse(file.read)
      raise Error, "invalid manifest" unless manifest["format"] == 1 && manifest["source"] == binding_hash

      actual = files_under(target).reject { |name, _| name == "manifest.json" }
      if manifest["sqlite"]
        snapshot = target.join("dataset.sqlite3")
        raise Error, "database mismatch" unless actual.delete("dataset.sqlite3")&.fetch("sha256") == manifest.fetch("snapshot_sha256")
        raise Error, "table mismatch" unless database_summary(snapshot) == manifest["sqlite"]
      end
      raise Error, "backup files mismatch" unless actual == manifest.fetch("files")

      if manifest.key?("checkpoint") && manifest["checkpoint"] != checkpoint(actual)
        raise Error, "snapshot checkpoint mismatch"
      end
      check_space!(target.dirname, estimate(manifest) / 2)
      rehearse(target, manifest)
      { "status" => "ok", "migration_id" => manifest.fetch("migration_id"), "manifest_sha256" => expected }
    rescue JSON::ParserError, KeyError, SystemCallError, StructuredDataset::Error
      raise Error, "backup verification incomplete"
    end

    private

    # Explicit paths keep both the original registry and any external Dataset
    # override out of the restored reader. Never execute a restored configuration.
    def rehearse(target, manifest)
      Dir.mktmpdir("kg-restore-", target.dirname.to_s) do |directory|
        temp = Pathname.new(directory)
        vault = temp.join("vault")
        FileUtils.cp_r(target.join("vault"), vault, preserve: true)
        snapshot = temp.join("dataset.sqlite3")
        expected = manifest.fetch("files").select { |name, _| name.start_with?("vault/") }
        raise Error, "restored files mismatch" unless files_under(vault, "vault/") == expected

        if manifest["sqlite"]
          FileUtils.cp(target.join("dataset.sqlite3"), snapshot)
          raise Error, "restored database mismatch" unless database_summary(snapshot) == manifest["sqlite"]
        end
        restored = Storage.new(vault_root: vault, database_path: snapshot)
        report = if manifest["group_a"]
                   if manifest["previous_sha256"]
                     raise Error, "retained generation mismatch" unless Runtime::Migration.new(vault_root: vault).previous_digest == manifest["previous_sha256"]
                   end
                   authority = Runtime::Authority.new(vault)
                   reader = Runtime::Persistent.new(authority, manifest.fetch("group_a"))
                   reader.verify
                   restored.snapshot_status(reader)
                 else
                   restored.status
                 end
        unless report.reject { |k, _| k == "sdk_version" } == manifest.fetch("diagnostics").reject { |k, _| k == "sdk_version" }
          raise Error, "restored diagnostics mismatch"
        end
      end
    end

    def checkpoint(files)
      prefix = "vault/#{KnowledgeSDK::RUNTIME_PATH}/"
      positions = {}
      files.each do |name, info|
        positions[name] = info.fetch("bytes") if name.start_with?(prefix) && name.end_with?(".jsonl")
      end
      { "layout" => KnowledgeSDK::RUNTIME_PATH, "resume" => "verify", "jsonl_bytes" => positions }
    end

    def estimate(inventory)
      files = inventory.fetch("files").values.sum { |file| file.fetch("bytes") + 4096 }
      sqlite = inventory["sqlite"] ? inventory["sqlite"].fetch("bytes") : 0
      2 * (files + sqlite + 1024 * 1024)
    end

    def check_space!(parent, required)
      executable = %w[/bin/df /usr/bin/df].find { |file| File.executable?(file) }
      raise Error, "cannot determine available space" unless executable
      output, _, result = Open3.capture3({ "LC_ALL" => "C" }, executable, "-Pk", parent.to_s)
      fields = output.lines.last.to_s.split
      unless result.success? && /\A[0-9]+\z/.match?(fields[3]) && fields[4].to_s.end_with?("%")
        raise Error, "cannot determine available space"
      end
      raise Error, "insufficient space for snapshot" if fields[3].to_i * 1024 < required
    end

    def sha(path)
      Digest::SHA256.file(path.to_s).hexdigest
    end

    def digest(value)
      Digest::SHA256.hexdigest(JSON.generate(value))
    end

    def binding_hash
      digest([@root.to_s, @path.to_s, canonical_path(KnowledgeSDK.config_path).to_s])
    end

    def external_destination(destination)
      path = Pathname.new(destination).expand_path
      path = path.dirname.realpath.join(path.basename)
      if path.symlink? || path == @root || path.to_s.start_with?(@root.to_s + "/") ||
         [@path, canonical_path(KnowledgeSDK.config_path)].any? { |source| source == path || source.to_s.start_with?(path.to_s + "/") }
        raise Error, "backup must be outside source"
      end
      path
    end

    def regular?(path)
      path.file? && !path.symlink?
    end

    def metadata(path)
      raise Error, "unsupported file in storage" unless regular?(path)
      { "bytes" => path.size, "sha256" => sha(path) }
    end

    def files_under(root, prefix = "", exclude = [])
      files = {}
      Find.find(root.to_s, ignore_error: false) do |entry|
        path = Pathname.new(entry)
        raise Error, "symlink in storage" if path.symlink?
        next if path.directory? || exclude.include?(path.to_s)

        files[prefix + path.relative_path_from(root).to_s] = metadata(path)
      end
      files
    end

    def include_config_in_backup?
      true
    end

    def source_inventory
      config = canonical_path(KnowledgeSDK.config_path)
      raise Error, "unsafe source" if config.symlink? || @path.symlink? || config == @path
      excluded = ["", "-wal", "-shm", "-journal"].map { |suffix| @path.to_s + suffix }
      if excluded.drop(1).any? { |file| File.exist?(file) && !@path.exist? } || excluded.include?(config.to_s)
        raise Error, "ambiguous database sidecars"
      end
      files = files_under(@root, "vault/", excluded)
      files["config.yml"] = metadata(config) if include_config_in_backup? && config.exist?
      generation = Runtime::Authority.new(@root).active
      if generation
        Runtime.persistent(@root).verify
        pinned = Runtime::Authority.new(@root).state["previous"]
        raise Error, "legacy generation changed" unless Runtime::Migration.new(vault_root: @root).previous_digest == pinned
      end
      inventory = { "source" => binding_hash, "sdk" => VERSION, "profile" => KnowledgeSDK.profile_for(@root),
        "plugins" => PluginRegistry.new.all.map { |p| p.values_at("name", "version") },
        "files" => files, "sqlite" => @path.exist? ? database_summary(@path) : nil }
      inventory["group_a"] = generation if generation
      inventory
    end

    def copy_files(inventory, target)
      Dir.mkdir(target.join("vault"), 0o700)
      inventory["files"].each_key do |name|
        source = name == "config.yml" ? canonical_path(KnowledgeSDK.config_path) : @root.join(name.delete_prefix("vault/"))
        raise Error, "source changed" unless source.realpath == source && regular?(source)
        out = target.join(name)
        FileUtils.mkdir_p(out.dirname, mode: 0o700)
        File.open(out, "wx", 0o600) { |io| IO.copy_stream(source.to_s, io); io.fsync }
      end
    end

    def table_summary(db, name, limit = nil)
      table = '"' + name.gsub('"', '""') + '"'
      count = 0
      hash = Digest::SHA256.new
      sql = "SELECT * FROM #{table} ORDER BY rowid"
      sql += " LIMIT #{Integer(limit)}" if limit
      db.execute(sql) do |record|
        count += 1
        values = record.select { |key, _| key.is_a?(String) }.map do |key, value|
          [key, value.is_a?(String) ? [value.encoding == Encoding::BINARY ? "blob" : "text", value.unpack1("H*")] : value]
        end
        hash.update(JSON.generate(values) + "\n")
      end
      { "rows" => count, "sha256" => hash.hexdigest }
    end

    def database_summary(path)
      StructuredDataset::Database.new(vault_root: @root, path: path).with_read_connection do |db|
        raise Error, "database integrity failure" unless db.get_first_value("PRAGMA integrity_check") == "ok" &&
                                                       db.get_first_row("PRAGMA foreign_key_check").nil?
        tables = {}
        db.execute("SELECT name FROM sqlite_master WHERE type='table' ORDER BY name").each do |row|
          name = row.fetch("name")
          tables[name] = table_summary(db, name)
        end
        schema = db.execute("SELECT type, name, sql FROM sqlite_master ORDER BY type, name")
        bytes = db.get_first_value("PRAGMA page_size") * db.get_first_value("PRAGMA page_count")
        { "version" => db.get_first_value("PRAGMA user_version"), "tables" => tables, "bytes" => bytes,
          "schema_sha256" => digest(schema.map { |r| r.values_at("type", "name", "sql") }) }
      end
    end

    def copy_database(path)
      StructuredDataset::Database.new(vault_root: @root, path: @path).with_read_connection do |source|
        raise Error, "SQLite backup unavailable" unless defined?(SQLite3::Backup)

        File.open(path, "wx", 0o600) {}
        SQLite3::Database.new(path.to_s) do |output|
          backup = SQLite3::Backup.new(output, "main", source, "main")
          begin
            raise Error, "SQLite backup incomplete" unless backup.step(-1) == 101
          ensure
            backup.finish
          end
        end
        # Reopen after sqlite3_backup has replaced the destination header.
        SQLite3::Database.new(path.to_s) do |output|
          raise Error, "cannot seal snapshot" unless output.get_first_value("PRAGMA journal_mode=DELETE") == "delete"
        end
        File.open(path, &:fsync)
        # Some SQLite builds leave the private shared-memory index behind.
        sidecar = Pathname.new("#{path}-shm")
        sidecar.delete if regular?(sidecar)
      end
    end
  end
end
