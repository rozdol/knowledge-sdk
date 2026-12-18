# frozen_string_literal: true

module KnowledgeSDK
  # Explicit offline migration of an owner-controlled copy. No registry writes,
  # operator window, signing, subscriber dispatch or production cutover.
  class LocalMigration < Storage::Pilot
    PROFILE = "local-checksum-v1".freeze

    def initialize(vault_root:)
      raise Error, "explicit Vault path required" if vault_root.to_s.strip.empty?
      input = Pathname.new(vault_root).expand_path
      raise Error, "expected a local Vault directory" unless input.directory? && !input.symlink?
      root = input.realpath
      db = root.join(DATASET_PATH)
      [root, db.dirname, db].each do |path|
        unless !path.symlink? && (path == db ? path.file? : path.directory?) &&
               path.stat.uid == Process.euid && path.stat.mode & 0o200 != 0 && path.writable?
          raise Error, "expected an owner-writable Vault with a local Dataset v3 database"
        end
      end
      config = canonical_path(KnowledgeSDK.config_path)
      raise Error, "expected SDK configuration outside Vault" if config.symlink? || config.ascend.include?(root)
      override = ENV["KG_DATASET_DB"].to_s
      unless KnowledgeSDK.dataset_path(root) == db && (override.strip.empty? || Pathname.new(override).expand_path(root) == db)
        raise Error, "external Dataset configuration"
      end
      raise Error, "linked Runtime" if root.join(RUNTIME_PATH).symlink?
      @base = Pathname.new(Dir.home).realpath.join(".knowledge-sdk")
      @home = @base.join("local-migrations", Digest::SHA256.hexdigest(root.to_s))
      @state = @home.join("state")
      if @home.ascend.include?(root) || root.ascend.include?(@home.dirname)
        raise Error, "local backup must be outside the Vault"
      end
      super(vault_root: root, database_path: db)
    end

    # The directory lock serializes local installers even before state exists.
    # Pilot additionally uses StorageGate and rechecks the full plan at apply.
    def run(action = :apply)
      raise Error, "unknown local operation" unless [:apply, :check, :rollback].include?(action)
      File.open(@path.dirname) do |lock|
        raise Error, "another local migration is running" unless lock.flock(File::LOCK_EX | File::LOCK_NB)
        inspect_source!
        private_home!(false)
        if @state.exist? || @state.symlink?
          return existing(action) unless interrupted_state?
          raise Error, "installation interrupted before state publication" unless action == :apply
        end
        raise Error, "no local migration to roll back" if action == :rollback
        review = preflight
        return review.merge("mode" => "eligible") if action == :check

        private_home!(true)
        # A crash in the first atomic state write precedes both DDL statements.
        # Only quarantine its private leftovers after preflight ruled out both logs.
        if interrupted_state?
          File.rename(@state, @home.join("interrupted-#{SecureRandom.uuid}"))
          File.open(@home, &:fsync)
        end
        before = @home.join("before-#{SecureRandom.uuid}")
        plan_hash = review.fetch("plan_sha256")
        copy = snapshot(before, expected: plan_hash, writers_stopped: true)
        result = migrate(@state, expected: plan_hash, backup: before,
                         manifest: copy.fetch("manifest_sha256"), writers_stopped: true)
        result.merge("backup" => before.to_s, "state" => @state.to_s)
      end
    end

    def local_session(event_bus: nil)
      private_home!(false)
      session(@state, event_bus: event_bus)
    end

    private

    def integrity_settings
      { "integrity" => PROFILE }
    end

    def valid_integrity?(data)
      data["integrity"] == PROFILE && !data.key?("secret")
    end

    def derive(data, label)
      scope = [PROFILE, data.fetch("source"), data.fetch("migration_id"), label]
      JournalIntegrity::LocalChecksum.new(JSON.generate(scope))
    end

    # A local backup must not collect unrelated Vault registrations or credentials.
    def include_config_in_backup?
      false
    end

    def private_home!(create)
      [@base, @home.dirname, @home].each do |dir|
        raise Error, "linked migration directory" if dir.symlink?
        Dir.mkdir(dir, 0o700) if create && !dir.exist?
        next unless dir.exist?
        mask = dir == @base ? 0o022 : 0o077
        unless dir.directory? && dir.stat.uid == Process.euid && (dir.stat.mode & mask).zero?
          raise Error, "unsafe migration directory"
        end
      end
    end

    def interrupted_state?
      return false if @state.symlink? || !@state.directory? || @state.stat.uid != Process.euid ||
                      (@state.stat.mode & 0o077) != 0
      files = @state.children
      files.size <= 1 && files.all? do |file|
        File.fnmatch?(".orchestration*.tmp", file.basename.to_s) && regular?(file) &&
          file.stat.uid == Process.euid && file.stat.nlink == 1 && (file.stat.mode & 0o077).zero?
      end
    end

    def inspect_source!
      ensure_idle!
      StorageGate.read(@root) do
        Find.find(@root.to_s, ignore_error: false) do |entry|
          stat = File.lstat(entry)
          next if stat.directory? || (stat.file? && stat.nlink == 1)
          raise Error, "links or special files in Vault"
        end
        raise Error, "embedded Runtime requires separate migration" if @root.join("_System/KnowledgeGraph/Runtime").exist?
        raise Error, "Runtime SQLite requires a separate procedure" if Runtime::Authority.new(@root).active
      end
      check_handles!
    end

    def check_handles!
      lsof = %w[/usr/sbin/lsof /usr/bin/lsof /sbin/lsof].find { |p| File.executable?(p) }
      return unless lsof
      files = ["", "-shm", "-wal", "-journal"].map { |s| @path.to_s + s }.select { |p| File.exist?(p) }
      output, errors, result = Open3.capture3(lsof, "-nP", "-Fp", *files)
      raise Error, "close applications using the Dataset" unless output.empty?
      raise Error, "unable to check open database handles" unless result.exitstatus == 1 && errors.empty?
    end

    def offline!(confirmed)
      super
      check_handles!
    end

    def existing(action)
      _, data = load_state(@state)
      backup = Pathname.new(data.fetch("postflight_backup"))
      unless backup.dirname == @home && /\Abefore-[a-f0-9-]+\z/.match?(backup.basename.to_s)
        raise Error, "unexpected local backup path"
      end
      manifest = data.fetch("manifest_sha256")
      copy = verify(backup, expected: manifest)
      raise Error, "wrong local backup" unless copy["migration_id"] == data.fetch("migration_id")
      raise Error, "pending journal requires recovery" if @state.children.any? { |p| p.extname == ".journal" }
      report = copy.merge("state" => @state.to_s, "backup" => backup.to_s, "mode" => data.fetch("mode"))
      case data.fetch("mode")
      when "installing"
        raise Error, "interrupted migration, resume with the original command" unless action == :apply
        check_handles!
        report.merge(resume_install(@state)).merge("resumed" => true)
      when "ready"
        StorageGate.read(@root) do
          verify_history!
          database_summary(@path)
          raise Error, "storage requires review" unless status["status"] == "ok"
          current = local_session
          report["pending_events"] = pending_count(current.outbox)
          raise Error, "outstanding events in local outbox" unless report["pending_events"].zero?
          DatasetOperations.new(current.writer.insert_log).verify_history!(@root, current.graph.audit_log, current.outbox)
        end
        return report.merge("already_ready" => true) unless action == :rollback
        latest = @home.join("latest-#{SecureRandom.uuid}")
        result = return_to_legacy(@state, latest: latest, writers_stopped: true)
        report.merge(result).merge("latest" => latest.to_s)
      when "legacy"
        raise Error, "local migration already rolled back" if action == :apply
        expected = data.fetch("latest_manifest_sha256")
        latest = @home.children.find do |dir|
          file = dir.join("manifest.json")
          dir.basename.to_s.start_with?("latest-") && !dir.symlink? && regular?(file) && sha(file) == expected
        end
        raise Error, "latest local backup missing" unless latest
        verify(latest, expected: expected)
        report.merge("latest" => latest.to_s, "latest_manifest_sha256" => expected)
      else
        raise Error, "unknown local migration state"
      end
    end
  end
end
