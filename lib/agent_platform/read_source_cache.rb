# frozen_string_literal: true
require "digest"
require "thread"

module AgentPlatform
  # A bounded parse cache, not a result/authorization cache. Only immutable input
  # snapshots are shared; every invocation still projects through current policy
  # and reads fresh Dataset/runtime sources. Scoped to one read-only host/Vault.
  class ReadSourceCache
    Version = Struct.new(:signature, :files, :bytes, keyword_init: true)
    def initialize(vault_root:)
      @root = File.realpath(vault_root)
      @mutex = Mutex.new
      @fingerprint_mutex = Mutex.new
      @scan_mutex = Mutex.new
      @file_fingerprints = {}
      reset(nil)
      @parsed = {}
    end

    def version
      fingerprint
    end

    def graph(version: nil)
      fetch(:@graph, version) { KnowledgeIntelligence::GraphSnapshot.load(vault_root: @root) }
    end

    def captures(version: nil)
      fetch(:@captures, version) do
        store = KnowledgeCapture::Store.new(vault_root: @root, snapshot: true)
        store.all
        store
      end
    end

    def projection(key)
      @mutex.synchronize do
        key = [@signature, key].freeze
        value = @projections.delete(key)
        return @projections[key] = value if value
        value = yield
        @projections.shift while @projections.length >= 8
        @projections[key] = value
      end
    end

    # Immutable raw inputs only. Never cache a visibility decision or an HTTP
    # page. Rebind on every authenticated generation and fence in-flight clears.
    def indexed_snapshot(version, operation)
      slot = @mutex.synchronize do
        if version != @parsed_version
          @parsed_version = version
          @parsed = {}
        end
        return @parsed.fetch(operation) if @parsed.key?(operation)

        @parsed
      end
      value = yield
      @mutex.synchronize { slot[operation] = value if value && slot.equal?(@parsed) }
      value
    end

    def clear
      @mutex.synchronize do
        reset(nil)
        @parsed = {}
        @fingerprint_mutex.synchronize { @file_fingerprints.clear }
      end
    end

    private

    def reset(signature)
      @signature, @graph, @captures = signature, nil, nil
      @projections = {}
    end

    def fingerprint
      owner = false
      flight = @scan_mutex.synchronize do
        if @scan
          @scan
        else
          owner = true
          @scan = { ready: ConditionVariable.new }
        end
      end
      unless owner
        return @scan_mutex.synchronize do
          flight[:ready].wait(@scan_mutex) until flight[:done]
          raise flight[:error] if flight[:error]
          flight[:value]
        end
      end
      begin
        flight[:value] = scan_fingerprint
      rescue Exception => error
        flight[:error] = error
        raise
      ensure
        @scan_mutex.synchronize do
          flight[:done] = true
          @scan = nil
          flight[:ready].broadcast
        end
      end
      flight[:value]
    end

    def scan_fingerprint
      # Overlapping readers share only an in-flight observation. Once it finishes,
      # the next invocation must scan again; no TTL or completed-version reuse.
      # Do not hold a scan-wide mutex across filesystem I/O: one worker can
      # repeatedly reacquire it and starve concurrent reads. Merge immutable
      # metadata entries only at the boundary; every scan checks current stat.
      entries = @fingerprint_mutex.synchronize { @file_fingerprints.dup }
      begin
        paths = Dir.glob(File.join(@root, "**/*.md")).sort
        raise InvalidArguments, "read source bound reached" if paths.length > 50_000
        digest, bytes, seen = Digest::SHA256.new, 0, {}
        paths.each do |path|
          seen[path] = true
          stat = File.stat(path)
          bytes += stat.size
          raise InvalidArguments, "read source bound reached" if bytes > 32 * 1024 * 1024
          modified, changed = stat.mtime, stat.ctime
          stamp = [stat.dev, stat.ino, stat.size, modified.freeze, changed.freeze]
          entry = entries[path]
          # POSIX ctime cannot be restored with utime. Preserve content hashing
          # on filesystems exposing only coarse timestamps; never trust mtime alone.
          if entry && entry[0] == stamp && changed.nsec != 0
            file_digest = entry[1]
          else
            hash = Digest::SHA256.new
            read_bytes = 0
            File.open(path, "rb") do |file|
              while (chunk = file.read(65_536))
                read_bytes += chunk.bytesize
                raise InvalidArguments, "read source bound reached" if read_bytes > 32 * 1024 * 1024
                hash.update(chunk)
              end
            end
            file_digest = hash.digest
            after = File.stat(path)
            unchanged = [after.dev, after.ino, after.size, after.mtime, after.ctime] == stamp
            entries[path] = [stamp.freeze, file_digest.freeze] if unchanged
          end
          digest.update(path.delete_prefix(@root)).update("\0").update(file_digest)
        end
        entries.delete_if { |path, _| !seen.key?(path) }
        @fingerprint_mutex.synchronize { @file_fingerprints = entries }
        Version.new(signature: digest.hexdigest, files: paths.length, bytes: bytes).freeze
      end
    end

    def fetch(slot, version)
      signature = (version || fingerprint).signature
      @mutex.synchronize do
        reset(signature) unless @signature == signature
        existing = instance_variable_get(slot)
        return existing if existing
        value = yield
        # Never associate a snapshot with a fingerprint observed before drift.
        if fingerprint.signature == signature
          instance_variable_set(slot, value)
        else
          reset(nil)
        end
        value
      end
    end
  end
end
