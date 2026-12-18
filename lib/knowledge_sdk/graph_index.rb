# frozen_string_literal: true

require "openssl"
require "securerandom"
require "tmpdir"
require_relative "graph_index/source"
require_relative "graph_index/projection"
require_relative "graph_index/sync"
require_relative "graph_index/snapshot"

module KnowledgeSDK
  # Disposable owner-local projection. No writes to the canonical store.
  class GraphIndex
    private_constant :Source, :Projection
    FORMAT = 1
    class Error < KnowledgeSDK::Error; end

    def self.hash_json(value)
      Digest::SHA256.hexdigest(JSON.generate(value))
    end

    def self.tag(key, label, value)
      OpenSSL::HMAC.hexdigest("SHA256", key, JSON.generate([label, value]))
    end

    def initialize(vault_root:, config_path: KnowledgeSDK.config_path)
      @root = Pathname.new(vault_root).realpath
      @identity = GraphIndex.hash_json(@root.to_s)
      @base = Pathname.new(config_path).expand_path.dirname.join("graph-index-v1")
      @dir = @base.join(@identity)
      @pointer = @dir.join("current.json")
      @secret = @dir.join("key")
    rescue SystemCallError
      raise Error, "index_root_unavailable"
    end

    def status
      guarded do
        return { "status" => "missing" } unless prepare(false) && (@pointer.exist? || @pointer.symlink?)
        current = manifest(key(false)).fetch("active")
        validate(current) { check_source(current) }
        report(current)
      end
    rescue Error => e
      { "status" => e.message }
    end
    alias verify status

    def build
      update(:build)
    end

    def rebuild
      update(:rebuild)
    end

    def rollback
      update(:rollback)
    end

    private

    # Internal benchmark/candidate interface. Never return hydrated documents.
    def with_snapshot
      guarded do
        raise Error, "index_missing" unless prepare(false)
        secret = key(false)
        entry = manifest(secret).fetch("active")
        validate(entry) do |db|
          check_source(entry)
          result = yield Snapshot.new(db, @root, secret, entry.fetch("generation"))
          begin
            check_source(entry)
          rescue StorageGate::Unavailable
            raise
          rescue StandardError
            # The caller may already have materialized a policy-filtered view.
            raise Error, "stale", cause: nil
          end
          result
        end
      end
    end

    def guarded
      StorageGate.read(@root) do
        require "sqlite3"
        yield
      end
    rescue Error, StorageGate::Unavailable
      raise
    rescue LoadError
      raise Error, "index_sqlite_unavailable"
    rescue StandardError
      raise Error, "index_invalid", cause: nil
    end

    def prepare(create)
      parent = @base.dirname
      ancestor = parent
      ancestor = ancestor.parent until ancestor.exist?
      if ancestor.realpath.ascend.include?(@root)
        raise Error, "unsafe_index_directory"
      end
      FileUtils.mkdir_p(parent, mode: 0700) if create
      [@base, @dir].each do |path|
        if create
          begin
            Dir.mkdir(path, 0700)
            File.open(path.parent, &:fsync)
          rescue Errno::EEXIST
            # Validate the existing directory below.
          end
        end
        return false unless path.exist? || path.symlink?
        secure(path, true)
      end
      true
    end

    def secure(path, directory = false)
      stat = path.lstat
      valid = directory ? stat.directory? : stat.file? && stat.nlink == 1
      raise Error, "unsafe_index_permissions" unless valid && stat.owned? && (stat.mode & 077).zero?
      path
    end

    def key(create, repair: false)
      if create && !@secret.exist? && !@secret.symlink?
        atomic(@secret, SecureRandom.random_bytes(32))
      end
      bytes = secure(@secret).binread
      if repair && bytes.bytesize != 32
        bytes = SecureRandom.random_bytes(32)
        atomic(@secret, bytes)
      end
      raise Error, "index_invalid_key" unless bytes.bytesize == 32
      bytes
    end

    def atomic(path, bytes)
      tmp = @dir.join("pending-#{SecureRandom.hex(16)}")
      File.open(tmp, "wx", 0600) { |io| io.write(bytes); io.fsync }
      yield if block_given?
      File.rename(tmp, path)
      sync_directory
    ensure
      tmp.unlink if tmp && tmp.file?
    end

    def sync_directory
      File.open(@dir, &:fsync)
    end

    def manifest(secret)
      data = JSON.parse(secure(@pointer).binread)
      raise Error, "index_invalid_manifest" unless data.is_a?(Hash)
      signature = data.delete("signature")
      unless data["vault"] == @identity && data["format"] == FORMAT &&
             signature == GraphIndex.tag(secret, "manifest", data)
        raise Error, "index_invalid_manifest"
      end
      data
    end

    def report(entry)
      { "status" => "ok", "format" => FORMAT, "generation" => entry.fetch("generation") }
    end

    def check_source(entry)
      raise Error, "stale" unless Source.new(@root).digest == entry.fetch("source")
    end

    def structurally_valid?(db, _digest)
      db.execute("PRAGMA integrity_check") == [["ok"]] && db.execute("PRAGMA foreign_key_check").empty?
    end

    def validate(entry)
      generation = entry.fetch("generation")
      raise Error, "index_invalid_generation" unless /\A[a-f0-9]{32}\z/.match?(generation)
      path = secure(@dir.join("#{generation}.sqlite3"))
      %w[-journal -wal -shm].each do |suffix|
        sidecar = Pathname.new(path.to_s + suffix)
        raise Error, "index_sidecar" if sidecar.exist? || sidecar.symlink?
      end
      raise Error, "index_checksum" unless Digest::SHA256.file(path).hexdigest == entry.fetch("sha256")
      db = SQLite3::Database.new(path.to_s, readonly: true)
      metadata = db.execute("SELECT key,value FROM index_metadata").to_h
      unless db.get_first_value("PRAGMA user_version") == FORMAT &&
             structurally_valid?(db, entry.fetch("sha256")) &&
             metadata["format"] == FORMAT.to_s && metadata["generation"] == JSON.generate(generation) &&
             metadata["source"] == JSON.generate(entry.fetch("source"))
        raise Error, "index_integrity"
      end
      yield db
    ensure
      db.close if db
    end

    def update(operation, hints: [], sequence: nil)
      guarded do
        raise Error, "index_missing" unless prepare(operation != :rollback)
        File.open(@dir) do |lock|
          raise Error, "index_busy" unless lock.flock(File::LOCK_EX | File::LOCK_NB)
          exists = @pointer.exist? || @pointer.symlink?
          secure(@pointer) if exists
          raise Error, "index_exists" if exists && operation == :build
          secret = key(operation != :rollback, repair: operation == :rebuild || operation == :sync)
          old = previous_manifest(secret, exists, operation)
          previous = [old["active"], old["previous"]].compact.find { |item| intact?(item) }
          if operation == :sync
            base = previous if previous == old["active"]
            entry = reconcile(secret, base, hints, sequence)
            if entry.equal?(base)
              cleanup([base, old["previous"]].compact.map { |item| item.fetch("generation") })
              return report(base)
            end
          elsif operation == :rollback
            entry = old["previous"] || raise(Error, "index_no_previous")
            previous = nil if entry == previous
          else
            entry = generate(secret)
          end
          validate(entry) { true }
          data = { "format" => FORMAT, "vault" => @identity, "active" => entry, "previous" => previous }
          data["signature"] = GraphIndex.tag(secret, "manifest", data)
          atomic(@pointer, JSON.generate(data)) { check_source(entry) }
          cleanup([entry, previous].compact.map { |item| item.fetch("generation") })
          report(entry)
        end
      end
    end

    def previous_manifest(secret, exists, operation)
      exists ? manifest(secret) : {}
    rescue JSON::ParserError, Error
      raise unless operation == :rebuild || operation == :sync
      {}
    end

    def intact?(entry)
      validate(entry) { true }
    rescue Error, SystemCallError, SQLite3::Exception
      false
    end

    def generate(secret, source: Source.new(@root), base: nil, selected: nil, sequence: nil)
      generation = SecureRandom.hex(16)
      path = @dir.join("#{generation}.sqlite3")
      Dir.mktmpdir("building-", @dir.to_s) do |tmp|
        file = File.join(tmp, "graph.sqlite3")
        File.open(file, "wx", 0600) do |output|
          if base
            original = secure(@dir.join("#{base.fetch('generation')}.sqlite3"))
            File.open(original, "rb") { |input| IO.copy_stream(input, output) }
          end
        end
        if base && Digest::SHA256.file(file).hexdigest != base.fetch("sha256")
          raise Error, "index_checksum"
        end
        db = SQLite3::Database.new(file)
        begin
          db.execute_batch("PRAGMA foreign_keys=ON; PRAGMA temp_store=MEMORY; PRAGMA synchronous=FULL;")
          Projection.new(db, @root, secret).write(source, generation, selected: selected, sequence: sequence)
        ensure
          db.close
        end
        File.open(file, &:fsync)
        digest = Digest::SHA256.file(file).hexdigest
        File.rename(file, path)
        sync_directory
        { "generation" => generation, "sha256" => digest, "source" => source.digest }
      end
    end

    def cleanup(keep)
      @dir.children.each do |path|
        name = path.basename.to_s
        if name.match?(/\Abuilding-\d+-\d+-[a-z0-9-]+\z/) && !path.symlink?
          FileUtils.remove_entry_secure(path.to_s)
        elsif name.match?(/\A(?:pending-[a-f0-9]{32}|[a-f0-9]{32}\.sqlite3)\z/) && !keep.include?(name.split(".").first)
          path.unlink
        end
      end
    rescue SystemCallError
      # Publication is durable. Retry garbage collection on the next build.
      nil
    end
  end
end
