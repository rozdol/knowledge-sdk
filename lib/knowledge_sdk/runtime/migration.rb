# frozen_string_literal: true

module KnowledgeSDK
  module Runtime
    class Migration
      def initialize(vault_root:, batch_size: 256)
        @a = Authority.new(vault_root)
        @root = @a.root
        @batch = Integer(batch_size)
        raise ArgumentError unless (1..4096).cover?(@batch)
        @stage = @a.home.join("stage.sqlite3")
      end

      def prepare
        locked do
          raise Error if @a.active
          import
        end
      end

      # v18 does not participate in StorageGate. Operator isolation is mandatory.
      def activate(writers_stopped: false)
        raise Error, "stop all legacy writers first" unless writers_stopped == true
        locked do
          data = @a.state
          if data
            return Runtime.persistent(@root).verify if data["phase"] == "active"
            raise Error, "resume rollback" unless data["phase"] == "switching"
            generation = data.fetch("generation")
          else
            raise Error if @a.active
            import
            generation = @generation
            @a.select!("switching", generation, "previous" => history_hash(@a.dir),
              "initial" => Digest::SHA256.file(@stage).hexdigest)
          end
          publish(generation)
        end
      end

      # Only on a separate restored tree. The trusted digest comes from
      # Storage.verify's externally pinned manifest, never from Vault metadata.
      def bind_restored_copy(expected_sha256:, expected_previous_sha256: nil, writers_stopped: false)
        raise Error unless writers_stopped == true
        locked do
          raise Error if @a.state || !@a.safe_file?(@a.db) || Digest::SHA256.file(@a.db).hexdigest != expected_sha256
          raise Error unless @a.safe_file?(@a.marker) && @a.marker.size == 64
          generation = @a.marker.binread
          raise Error unless Files::FINGERPRINT.match?(generation) &&
            @a.token?(@a.dir.join("receipts"), generation) &&
            @a.token?(@a.dir.join("audit.jsonl", "sealed"), generation)
          counts = Persistent.new(@a, generation).verify
          # A trusted database digest alone does not authenticate the retained
          # files. Require a separate pinned manifest before in-place rollback.
          metadata = {}
          if expected_previous_sha256
            check_previous!(@a.previous, expected_previous_sha256)
            metadata["previous"] = expected_previous_sha256
          end
          @a.select!("active", generation, metadata)
          counts
        end
      end

      def verify
        StorageGate.read(@root) { active.verify }
      end

      # Materialize only group A, always in a new private destination.
      def export_v18(destination)
        StorageGate.read(@root) do
          source = active
          counts = source.verify
          dest = Pathname.new(destination).expand_path
          dest = dest.dirname.realpath.join(dest.basename)
          raise Error if dest.ascend.include?(@root) || dest.exist? || dest.symlink?
          Dir.mktmpdir(".export-", dest.dirname.to_s) do |tmp|
            vault = Pathname.new(tmp).join("vault")
            dir = vault.join(RUNTIME_PATH)
            FileUtils.mkdir_p(dir.join("receipts"), mode: 0o700)
            File.open(dir.join("audit.jsonl"), "wx", 0o600) do |io|
              io.binmode
              source.each_audit { |row| io.write(row) }
              io.fsync
            end
            source.each_receipt { |key, raw| @a.publish(vault.join(Files.receipt_path(key)), raw) }
            compare!(Files.new(vault_root: vault), source)
            File.rename(vault, dest)
            File.open(dest.dirname, &:fsync)
          end
          counts
        end
      end

      private

      def active
        Runtime.persistent(@root) || raise(Error, "runtime not active")
      end

      def locked
        require "sqlite3"
        StorageGate.write(@root) do
          pending = StorageGate.marker(@root)
          raise StorageGate::Unavailable if pending.exist? || pending.symlink?
          raise Error if @a.dir.symlink? || @a.dir.dirname.symlink?
          raise Error if @a.dir.exist? && (!@a.dir.directory? || @a.dir.realpath != @a.dir)
          @a.check_home!
          FileUtils.mkdir_p(@a.home, mode: 0o700)
          @a.check_home!
          yield
        end
      rescue SQLite3::Exception, SystemCallError, JSON::ParserError, KeyError, TypeError
        raise Error, "runtime migration stopped", cause: nil
      end

      def import
        %w[receipts audit.jsonl].each do |name|
          path = @a.dir.join(name)
          raise Error if path.symlink?
          next unless path.exist?
          raise Error unless name == "receipts" ? path.directory? : @a.safe_file?(path)
        end
        raise Error if @stage.symlink? || (@stage.exist? && !@a.safe_file?(@stage))
        db = SQLite3::Database.new(@stage.to_s)
        db.execute_batch(<<~SQL)
          PRAGMA journal_mode=DELETE;
          PRAGMA synchronous=FULL;
          CREATE TABLE IF NOT EXISTS a_meta(generation TEXT NOT NULL,version INTEGER DEFAULT 1,attempts INTEGER,receipts INTEGER);
          CREATE TABLE IF NOT EXISTS a_audit(seq INTEGER PRIMARY KEY,id TEXT UNIQUE NOT NULL,key TEXT NOT NULL,raw BLOB NOT NULL,hash TEXT NOT NULL);
          CREATE INDEX IF NOT EXISTS a_by_key ON a_audit(key);
          CREATE TABLE IF NOT EXISTS a_receipts(seq INTEGER PRIMARY KEY,key TEXT UNIQUE NOT NULL,raw BLOB NOT NULL,hash TEXT NOT NULL);
          CREATE TABLE IF NOT EXISTS a_batches(kind TEXT,n INTEGER,hash TEXT,PRIMARY KEY(kind,n));
        SQL
        @generation = db.get_first_value("SELECT generation FROM a_meta")
        unless @generation
          @generation = SecureRandom.hex(32)
          db.execute("INSERT INTO a_meta(generation) VALUES(?)", [@generation])
        end
        @reused = 0
        files = Files.new(vault_root: @root)
        history = HistoryCheck.new
        sync(db, "a_audit", files.each_audit, history)
        sync(db, "a_receipts", files.each_receipt, history)
        Persistent.inventory!(db)
        raise Error unless db.get_first_value("PRAGMA integrity_check") == "ok"
        history.complete!
        { "generation" => @generation, "reused_batches" => @reused }
      ensure
        db&.close
      end

      def sync(db, table, stream, history)
        offset = 0
        dirty = false
        stream.each_slice(@batch) do |rows|
          records = rows.map do |item|
            key, raw = table == "a_audit" ? [nil, item] : item
            raise Error unless raw
            data = JSON.parse(raw.dup)
            raise Error unless data.is_a?(Hash) && Files::FINGERPRINT.match?(data.fetch("fingerprint"))
            if key
              history.receipt(key, data)
              raise Error unless key == data["fingerprint"] && data["result"].is_a?(Hash) && data["result"]["intent_type"].is_a?(String)
              [key, raw, Digest::SHA256.hexdigest(raw)]
            else
              history.event(data)
              raise Error unless raw.end_with?("\n") && data["id"].is_a?(String) && !data["id"].empty?
              [data["id"], data["fingerprint"], raw, Digest::SHA256.hexdigest(raw)]
            end
          end
          hash = Digest::SHA256.hexdigest(records.map(&:last).join)
          unless dirty
            old = db.execute("SELECT * FROM #{table} WHERE seq>? ORDER BY seq LIMIT ?", [offset, @batch])
            checkpoint = db.get_first_value("SELECT hash FROM a_batches WHERE kind=? AND n=?", [table, offset])
            valid = old.size == records.size && old.each_with_index.all? do |row, i|
              row[0] == offset + i + 1 && row.drop(1) == records[i]
            end
            raise Error, "damaged checkpoint" if hash == checkpoint && !valid && old.size == records.size
            dirty = !valid || hash != checkpoint
          end
          if dirty
            db.transaction do
              truncate(db, table, offset)
              records.each do |record|
                id, key, raw = table == "a_audit" ? record : [nil, *record]
                Persistent.insert(db, id, key, raw)
              end
              db.execute("INSERT INTO a_batches VALUES(?,?,?)", [table, offset, hash])
            end
            checkpointed(table, offset)
          else
            @reused += 1
          end
          offset += records.size
        end
        db.transaction { truncate(db, table, offset) }
      end

      def checkpointed(_table, _offset)
        # Fault injection seam after durable COMMIT.
      end

      def truncate(db, table, offset)
        db.execute("DELETE FROM #{table} WHERE seq>?", [offset])
        db.execute("DELETE FROM a_batches WHERE kind=? AND n>=?", [table, offset])
      end

      def publish(gen)
        FileUtils.mkdir_p(@a.dir, mode: 0o700)
        previous = @a.previous
        raise Error if previous.symlink?
        Dir.mkdir(previous, 0o700) unless previous.exist?
        raise Error unless previous.directory?
        unless @a.db.exist?
          raise Error unless @a.safe_file?(@stage)
          Tempfile.create(".runtime", @a.dir.to_s) do |tmp|
            tmp.binmode
            IO.copy_stream(@stage.to_s, tmp)
            tmp.fsync
            tmp.close
            File.rename(tmp.path, @a.db)
          end
        end
        raise Error unless @a.safe_file?(@a.db) && Digest::SHA256.file(@stage) == Digest::SHA256.file(@a.db)
        source = Persistent.new(@a, gen)
        counts = source.verify
        %w[receipts audit.jsonl].each do |name|
          original, saved = @a.dir.join(name), previous.join(name)
          raise Error if original.symlink? || saved.symlink?
          unless saved.exist?
            if original.exist?
              raise Error unless name == "receipts" ? original.directory? : original.file?
              File.rename(original, saved)
            elsif name == "receipts"
              Dir.mkdir(saved, 0o700)
            else
              @a.publish(saved, "")
            end
            [previous, @a.dir].each { |dir| File.open(dir, &:fsync) }
          end
          if name == "audit.jsonl"
            Dir.mkdir(original, 0o700) unless original.exist?
            raise Error unless original.directory?
            original = original.join("sealed")
          end
          @a.publish(original, gen) unless original.exist?
          raise Error unless @a.token?(original, gen)
        end
        compare!(Files.new(vault_root: @root, history: previous), source)
        @a.publish(@a.marker, gen)
        state = @a.state
        check_previous!(previous, state.fetch("previous"))
        @a.select!("active", gen, state)
        counts
      end

      def compare!(files, source)
        Comparison.new(files, source).verify
      end
    end
  end
end
