# frozen_string_literal: true

require "openssl"
require "sqlite3"
require "securerandom"

module KnowledgeSDK
  class SemanticIndex
    # One active generation per Vault. The directory lock survives atomic rename.
    class Store
      def initialize(directory, root)
        @directory = File.realpath(directory)
        @cache_identity = identity(@directory)
        @root = root
        stat = File.stat(root)
        @identity = [stat.dev, stat.ino]
        @vault = Digest::SHA256.hexdigest(JSON.generate([root, stat.dev, stat.ino]))
        @prefix = File.join(@directory, "kg-semantic-v1-#{@vault}")
      end

      def verify_root!
        raise Unsafe unless @identity == identity(@root) && @root == File.realpath(@root)
      end

      def lock(create:)
        File.open(@directory) do |dir|
          raise Unsafe unless dir.stat.directory? && private_path?(dir.stat)
          raise Unsafe if @directory == @root || @directory.start_with?(@root + "/")
          raise Unsafe unless dir.flock(File::LOCK_EX)
          raise Unsafe unless @directory == File.realpath(@directory) && @cache_identity == identity(@directory)
          raise Unsafe unless File.identical?(dir, @directory)
          verify_root!
          @live = nil

          @dir = dir
          marker = @prefix + ".key"
          prefix = File.basename(@prefix) + "-"
          generations = Dir.children(@directory).select { |name| name.start_with?(prefix) }
          unless present?(marker)
            raise Unsafe unless generations.empty?
            return yield(nil) unless create

            temp = marker + "." + SecureRandom.hex(16)
            write(temp, SecureRandom.random_bytes(32))
            File.rename(temp, marker)
            dir.fsync
          end
          @key = read(marker)
          raise Unsafe unless @key.bytesize == 32

          @live = @prefix + "-" + sign("filename") + ".vectors"
          valid = File.basename(@live)
          owned = [valid, valid + ".partial", valid + ".0.sqlite3", valid + ".1.sqlite3"]
          raise Unsafe unless (generations - owned).empty?
          @stage = @live + ".partial"
          remove(@stage)
          @active = nil
          slots.each do |file|
            raise Unsafe if %w[-journal -wal -shm].any? { |s| present?(file + s) }
          end
          snapshot = load_generation if present?(@live)
          slots.each { |slot| remove(slot) unless slot == @active }
          yield snapshot
        ensure
          @db.close if @db && !@db.closed?
          @db = nil
          @dir = nil
        end
      end

      attr_reader :db

      def clear
        return unless @live

        remove(@live)
        slots.each { |file| remove(file) }
        @active = nil
      end

      # A database is disposable until the signed pointer is durable. No WAL,
      # shared cache or recovery of an uncommitted database is permitted.
      def publish(snapshot, populate)
        file = (slots - [@active]).first
        write(file, "")
        begin
          candidate = SQLite3::Database.new(file)
          # Defensive SQLite builds can silently ignore journal_mode=OFF.
          raise Unsafe unless candidate.get_first_value("PRAGMA journal_mode=MEMORY") == "memory"
          candidate.execute_batch("PRAGMA temp_store=MEMORY;
            PRAGMA cache_size=-4096; CREATE TABLE chunks(k TEXT PRIMARY KEY,id TEXT NOT NULL,
            terms BLOB NOT NULL, vector BLOB NOT NULL, norm REAL NOT NULL);")
          candidate.transaction do
            populate.call(candidate)
            checkpoint(:populated)
          end
          raise Unsafe unless candidate.get_first_value("PRAGMA quick_check") == "ok"
        ensure
          candidate.close if candidate
        end
        File.open(file, &:fsync)
        snapshot["sha"] = Digest::SHA256.file(file).hexdigest
        snapshot["slot"] = slots.index(file)
        data = JSON.generate(snapshot)
        write(@stage, sign(data) + "\n" + data)
        checkpoint(:staged)
        return false unless yield

        File.rename(@stage, @live)
        @active = file
        @dir.fsync
        checkpoint(:published)
        true
      ensure
        remove(@stage)
        slots.each { |slot| remove(slot) unless slot == @active }
      end

      private

      def slots
        [@live + ".0.sqlite3", @live + ".1.sqlite3"]
      end

      def identity(path)
        stat = File.stat(path)
        [stat.dev, stat.ino]
      end

      def checkpoint(_phase)
        # Fault injection seam.
      end

      def private_path?(stat)
        stat.uid == Process.euid && (stat.mode & 0o077).zero?
      end

      def present?(path)
        stat = File.lstat(path)
        raise Unsafe unless stat.file? && stat.nlink == 1 && private_path?(stat)

        true
      rescue Errno::ENOENT
        false
      end

      def read(path)
        File.open(path, File::RDONLY | File::NOFOLLOW) do |file|
          raise Unsafe unless present?(path) && File.identical?(file, path)

          file.binmode.read
        end
      end

      def write(path, data)
        File.open(path, File::WRONLY | File::EXCL | File::CREAT, 0o600) do |file|
          file.binmode.write(data)
          file.fsync
        end
      end

      def remove(path)
        return unless present?(path)

        File.unlink(path)
        @dir.fsync
      end

      def sign(data)
        OpenSSL::HMAC.new(@key, OpenSSL::Digest.new("SHA256")).update(@vault).update(data).hexdigest
      end

      def load_generation
        # RC1 used a monolithic JSON generation. Retire it without parsing
        # its potentially very large vector array.
        if File.size(@live) <= 8192
          mac, data = read(@live).split("\n", 2)
          info = JSON.parse(data) if data && mac == sign(data)
          if info && [0, 1].include?(info["slot"])
            file = slots.fetch(info["slot"])
            if present?(file) && Digest::SHA256.file(file).hexdigest == info["sha"]
              @db = SQLite3::Database.new(file, readonly: true)
              @db.execute_batch("PRAGMA query_only=ON; PRAGMA cache_size=-4096;")
              @active = file
              return info
            end
          end
        end
        clear
        nil
      end
    end
  end
end
