# frozen_string_literal: true

require "digest"
require "securerandom"
require "tempfile"

module KnowledgeSDK
  module Runtime
    # Authority is external to the Vault. The local marker can only veto access.
    class Authority
      attr_reader :root, :dir, :home, :db, :marker, :previous, :pointer

      def initialize(root)
        @root = Pathname.new(File.realpath(root))
        @dir = @root.join(RUNTIME_PATH)
        @marker = @dir.join("group-a.active")
        @db = @dir.join("runtime.sqlite3")
        @previous = @dir.join("group-a.previous")
        base = Pathname.new(KnowledgeSDK.config_path).expand_path.dirname
        base = base.realpath if base.directory?
        @home = base.join(
          "runtime-a", Digest::SHA256.hexdigest(@root.to_s))
        @pointer = @home.join("authority.json")
      end

      def check_home!
        raise Error if @home.ascend.include?(@root) || @home.symlink? || @home.dirname.symlink?
        return unless @home.exist?
        stat = @home.stat
        raise Error unless File.realpath(@home) == @home.to_s && stat.directory? && stat.uid == Process.uid && (stat.mode & 0o077).zero?
      end

      def state
        raise Error if @pointer.symlink?
        return unless @pointer.exist?
        check_home!
        raise Error unless @pointer.file? && @pointer.size < 4096
        data = JSON.parse(@pointer.binread)
        raise Error unless data.is_a?(Hash) && Files::FINGERPRINT.match?(data.fetch("generation")) &&
          data["root"] == @root.to_s && %w[switching active returning].include?(data["phase"])
        data
      rescue JSON::ParserError, KeyError, TypeError, SystemCallError
        raise Error, "invalid runtime authority", cause: nil
      end

      def active
        data = state
        unless data
          raise Error, "missing runtime authority" if [@marker, @previous, @db].any? { |p| p.exist? || p.symlink? } ||
            @dir.join("receipts").file? || @dir.join("audit.jsonl").directory?
          return
        end
        gen = data.fetch("generation")
        unless data["phase"] == "active" && File.realpath(@dir) == @dir.to_s && safe_file?(@db) &&
               [@marker, @dir.join("receipts"), @dir.join("audit.jsonl", "sealed")].all? { |p| token?(p, gen) }
          raise Error, "runtime recovery required"
        end
        gen
      end

      def safe_file?(path)
        path.file? && File.realpath(path) == path.to_s && path.stat.nlink == 1
      end

      def token?(path, value)
        safe_file?(path) && path.size == value.bytesize && path.binread == value
      end

      def publish(path, bytes)
        Tempfile.create(".group-a", path.dirname.to_s) do |file|
          file.binmode
          file.write(bytes)
          file.fsync
          file.close
          File.rename(file.path, path)
        end
        File.open(path.dirname, &:fsync)
      end

      def select!(phase, generation, metadata = {})
        publish(@pointer, JSON.generate(metadata.merge("root" => @root.to_s, "phase" => phase, "generation" => generation)))
      end
    end

    class Persistent
      attr_reader :authority

      def initialize(authority, generation, path: authority.db)
        @authority, @generation = authority, generation
        @path = path
        @connection = nil
      end

      def connect(write: false)
        if @connection
          raise Error, "snapshot expired" if write || @connection.closed? || @owner != Thread.current
          return yield @connection
        end
        begin
          require "sqlite3"
        rescue LoadError
          raise Error, "SQLite unavailable", cause: nil
        end
        path = @path
        raise Error if %w[-shm -wal -journal].any? do |suffix|
          p = Pathname.new(path.to_s + suffix)
          p.symlink? || (p.exist? && (suffix != "-journal" || !write || !@authority.safe_file?(p)))
        end
        mode = write ? SQLite3::Constants::Open::READWRITE : SQLite3::Constants::Open::READONLY
        db = SQLite3::Database.new(path.to_s, flags: mode)
        db.execute("PRAGMA query_only=ON") unless write
        db.execute("PRAGMA trusted_schema=OFF")
        db.execute("PRAGMA synchronous=FULL") if write
        # A dropped suffix or deleted receipt must never become a fresh Intent.
        generation = db.get_first_value(<<~SQL)
          SELECT generation FROM a_meta WHERE version=1
          AND attempts=(SELECT count(*) FROM a_audit)
          AND receipts=(SELECT count(*) FROM a_receipts)
        SQL
        raise Error, "runtime inventory mismatch" unless generation == @generation
        yield db
      rescue SQLite3::Exception, SystemCallError
        raise Error, "runtime unavailable", cause: nil
      ensure
        db&.close
      end

      def snapshot
        connect do |db|
          result = nil
          db.transaction do
            @connection = db
            @owner = Thread.current
            result = yield self
          end
          result
        end
      end

      def checked(row)
        return unless row
        raw, hash = row
        raise Error, "invalid runtime record" unless Digest::SHA256.hexdigest(raw) == hash
        raw.encoding == Encoding::BINARY ? raw : raw.b
      end

      def each_audit
        return enum_for(__method__) unless block_given?
        connect do |db|
          db.execute("SELECT raw,hash FROM a_audit ORDER BY seq") { |row| yield checked(row) }
        end
      end

      def find(id)
        connect { |db| checked(db.get_first_row("SELECT raw,hash FROM a_audit WHERE id=?", [id.to_s])) }
      end

      def size
        connect { |db| db.get_first_value("SELECT SUM(length(raw)) FROM a_audit") }
      end

      def receipt(key)
        Files.receipt_path(key)
        connect do |db|
          raw = checked(db.get_first_row("SELECT raw,hash FROM a_receipts WHERE key=?", [key]))
          unless raw
            db.execute("SELECT raw,hash FROM a_audit WHERE key=?", [key]) do |row|
              raise Error, "missing receipt" if JSON.parse(checked(row))["result"] == "success"
            end
          end
          raw
        end
      end

      def each_receipt
        return enum_for(__method__) unless block_given?
        connect do |db|
          db.execute("SELECT key,raw,hash FROM a_receipts ORDER BY key") { |key, raw, hash| yield key, checked([raw, hash]) }
        end
      end

      def self.inventory!(db)
        db.execute("UPDATE a_meta SET attempts=(SELECT count(*) FROM a_audit), receipts=(SELECT count(*) FROM a_receipts)")
      end

      def self.insert(db, id, key, raw)
        raise Error unless Files::FINGERPRINT.match?(key)
        hash = Digest::SHA256.hexdigest(raw)
        if id
          raise Error unless id.is_a?(String) && !id.empty?
          db.execute("INSERT INTO a_audit(id,key,raw,hash) VALUES(?,?,?,?)", [id, key, SQLite3::Blob.new(raw), hash])
        else
          db.execute("INSERT INTO a_receipts(key,raw,hash) VALUES(?,?,?)", [key, SQLite3::Blob.new(raw), hash])
        end
      end

      # The P0 decision is durable before this transaction. Retrying it after
      # lost acknowledgement accepts only an identical receipt and audit.
      def commit(events, receipts = {}, once: true)
        connect(write: true) do |db|
          db.transaction(:immediate) do
            receipts.each do |key, raw|
              prior = db.get_first_value("SELECT raw FROM a_receipts WHERE key=?", [key])
              raise Error, "receipt conflict" if prior && prior.b != raw.b
              Persistent.insert(db, nil, key, raw) unless prior
            end
            events.each do |event|
              id = event.fetch("id")
              raw = JSON.generate(event) + "\n"
              prior = db.get_first_value("SELECT raw FROM a_audit WHERE id=?", [id])
              raise Error, "audit conflict" if prior && (!once || JSON.parse(prior) != JSON.parse(raw))
              Persistent.insert(db, id, event.fetch("fingerprint"), raw) unless prior
            end
            Persistent.inventory!(db)
          end
        end
        events.last.fetch("id")
      end

      def verify
        connect do |db|
          raise Error unless db.get_first_value("PRAGMA integrity_check") == "ok"
          history = HistoryCheck.new
          counts = {}
          %w[a_audit a_receipts].each do |table|
            n = 0
            db.execute("SELECT * FROM #{table} ORDER BY 1") do |row|
              key, raw, hash = row.last(3)
              raise Error unless Digest::SHA256.hexdigest(raw) == hash
              data = JSON.parse(raw)
              raise Error unless data.is_a?(Hash) && Files::FINGERPRINT.match?(key) && data.fetch("fingerprint") == key
              if table == "a_receipts"
                history.receipt(key, data)
              else
                history.event(data)
                raise Error unless raw.end_with?("\n") && !raw.chomp.include?("\n")
              end
              n += 1
              raise Error if table == "a_audit" && (row[0] != n || data.fetch("id") != row[1])
            end
            counts[table] = n
          end
          history.complete!
          { "attempts" => counts["a_audit"], "receipts" => counts["a_receipts"] }
        end
      rescue JSON::ParserError, KeyError, TypeError
        raise Error, "invalid runtime history", cause: nil
      end
    end

    class Snapshot < Files
      attr_reader :persistent

      def initialize(root, connection)
        super(vault_root: root)
        @persistent = connection
      end
    end
    private_constant :Snapshot

    def self.with_snapshot(vault_root:)
      StorageGate.read(vault_root) do
        key = [Process.pid, File.expand_path(vault_root)]
        scopes = Thread.current[:kg_runtime_reads] ||= {}
        return yield scopes[key] if scopes.key?(key)
        sql = persistent(vault_root) || raise(Error, "runtime not active")
        sql.snapshot do |connection|
          scopes[key] = Snapshot.new(vault_root, connection)
          begin
            yield scopes.fetch(key)
          ensure
            scopes.delete(key)
          end
        end
      end
    end

    def self.persistent(root)
      scopes = Thread.current[:kg_runtime_reads]
      if scopes && !scopes.empty?
        reader = scopes[[Process.pid, File.expand_path(root)]]
        return reader.persistent if reader
      end
      return unless File.directory?(root)
      authority = Authority.new(root)
      gen = authority.active
      Persistent.new(authority, gen) if gen
    end
  end
end
