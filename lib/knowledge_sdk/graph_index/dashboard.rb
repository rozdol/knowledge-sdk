# frozen_string_literal: true

require_relative "dashboard_inventory"

module KnowledgeSDK
  class GraphIndex
    # Request-local inventory. Never let a SQL predicate define the source budget.
    class DashboardSource < Source
      MAX_ENTRIES = 100_000
      MAX_BYTES = 96 * 1024 * 1024
      MAX_FILE = 2 * 1024 * 1024

      def walk(root)
        inventory = DashboardInventory.new
        stack = [""]
        count = bytes = visited = 0
        stamps = {} unless @stamps
        until stack.empty?
          prefix = stack.pop
          inventory.each(File.join(root, prefix)) do |name, entry|
            raise Error if (count += 1) > MAX_ENTRIES
            next if name.start_with?(".")
            relative = prefix + name
            stat = entry || File.lstat(File.join(root, relative))
            raise Error if stat.symlink?
            if stat.directory?
              stack << relative + "/"
              next
            end
            system = relative.start_with?("_System/Schema/", "_System/Relationship Types/")
            next unless system || relative.end_with?(".md")
            next if relative.start_with?("_System/Templates/")
            raise Error unless stat.file? && stat.size <= MAX_FILE && (bytes += stat.size) <= MAX_BYTES
            visited += 1
            coarse = entry ? entry.coarse : stat.ctime.nsec.zero?
            stamp = entry ? entry.stamp : [stat.dev, stat.ino, stat.size, stat.mode, stat.uid, stat.gid, stat.mtime, stat.ctime]
            if @stamps
              raise Error unless @stamps[relative] == stamp
              if coarse
                raise Error unless @coarse.fetch(relative) == file_hash(File.join(root, relative), stat)
              end
            else
              stamps[relative] = stamp
              _size, digest = yield File.join(root, relative), relative, system, stat
              (@coarse ||= {})[relative] = digest if coarse
            end
          end
        end
        raise Error if @stamps && @stamps.size != visited
        @stamps ||= stamps.freeze
      end

      def file_hash(path, stat)
        Digest::SHA256.hexdigest(read_file(path, stat.size))
      end

      def read_file(path, size)
        flags = File::RDONLY | File::BINARY
        flags |= File::NONBLOCK if defined?(File::NONBLOCK)
        flags |= File::NOFOLLOW if defined?(File::NOFOLLOW)
        # Keep the same bounded binary read and no-follow flags, avoiding
        # a Ruby block and extra IO dispatch for each small Markdown file.
        bytes = File.read(path, size + 1, 0, mode: flags) || ""
        raise Error unless bytes.bytesize == size
        bytes
      end

      def verified_text(path)
        size, sha = files.fetch(path)
        text = read_file(File.join(@root, path), size).force_encoding(Encoding::UTF_8)
        raise Error unless text.valid_encoding? && Digest::SHA256.hexdigest(text) == sha
        text
      end

      def document(path)
        KnowledgeGraph::MarkdownDocument.parse(verified_text(path), source: path)
      end
    end
    private_constant :DashboardSource

    # Open only existing, authenticated generations. The transport scope can
    # reuse these inputs for its second Gateway invocation, never its results.
    class DashboardRead < GraphIndex
      MAX_INDEX = 256 * 1024 * 1024
      MAX_ROWS = 80_000
      MAX_DEPENDENCIES = 25_000
      MAX_PARSE = 32 * 1024 * 1024
      attr_reader :graph, :captures

      private :build, :rebuild, :sync, :rollback

      def load(operation, arguments, cache = nil)
        guarded do
          raise Error unless prepare(false)
          @entry = active
          @source = DashboardSource.new(@root)
          raise Error unless @source.files.size <= MAX_ROWS && @source.digest == @entry.fetch("source")
          validate(@entry) do |db|
            if cache && %i[contacts top captures].include?(operation)
              version = [@identity, @entry, @source.digest]
              parsed = cache.indexed_snapshot(version, operation) { hydrate(db, operation, arguments) }
              if parsed && !@graph
                @graph, @captures, paths = parsed
                paths.each { |path| @source.verified_text(path) }
              end
            else
              hydrate(db, operation, arguments)
            end
          end
        end
        self
      end

      def verify!
        guarded do
          @source.walk(@root)
          raise Error unless prepare(false) && active == @entry
        end
      end

      private

      # Only memoize a successful structural check. Every request still
      # authenticates the manifest, hashes the full DB and checks the source.
      INTEGRITY = {}
      INTEGRITY_LOCK = Mutex.new
      private_constant :INTEGRITY, :INTEGRITY_LOCK

      def structurally_valid?(db, digest)
        key = [@identity, digest, SQLite3::SQLITE_VERSION]
        return true if INTEGRITY_LOCK.synchronize { INTEGRITY.key?(key) }
        return false unless super

        raise Error unless active == @entry
        INTEGRITY_LOCK.synchronize do
          INTEGRITY.shift if INTEGRITY.size >= 8
          INTEGRITY[key] = true
        end
        true
      end

      def active
        raise Error unless secure(@secret).size == 32 && secure(@pointer).size <= 16_384
        entry = manifest(key(false)).fetch("active")
        generation = entry.fetch("generation")
        raise Error unless /\A[a-f0-9]{32}\z/.match?(generation)
        file = secure(@dir.join("#{generation}.sqlite3"))
        %w[-wal -shm -journal].each do |suffix|
          path = file.to_s + suffix
          raise Error if File.exist?(path) || File.symlink?(path)
        end
        stat = file.lstat
        raise Error if stat.size > MAX_INDEX
        stamp = [stat.dev, stat.ino, stat.size, stat.ctime, stat.mtime]
        raise Error if @stamp && @stamp != stamp
        @stamp ||= stamp.freeze
        entry
      end

      def hydrate(db, operation, arguments)
        # Entire candidate universe, including hidden endpoints. Only ReadViews
        # can turn records into visible items. Unknown references remain absent.
        paths, ids, pending = {}, {}, {}
        edges = []
        memory = %i[captures capture].include?(operation)
        with_edges = %i[contact relations].include?(operation)
        endpoints = with_edges ? "r.subject_id,r.object_id" : "NULL,NULL"
        relationship_join = with_edges ? "LEFT JOIN relationships r ON r.id=d.document_id" : ""
        db.execute(<<~SQL) do |path, id, type, capture, left, right|
          SELECT d.path,d.document_id,e.type,c.id,#{endpoints} FROM documents d
          LEFT JOIN entities e ON e.id=d.document_id
          LEFT JOIN captures c ON c.id=d.document_id
          #{relationship_join}
          LIMIT #{MAX_ROWS + 1}
        SQL
          raise Error if (@rows = @rows.to_i + 1) > MAX_ROWS
          if capture
            pending[path] = true if memory
          elsif type
            ids[id] = path
            paths[path.sub(/\.md\z/, "")] = path
            pending[path] = true if type == "person" && %i[contacts top contact].include?(operation)
            pending[path] = true if type == "interaction" && %i[top contact].include?(operation)
            pending[path] = true if type == "introduction" && operation == :contact
            if with_edges && type == "relationship"
              edges << [path, left, right]
            end
          end
        end
        raise Error unless @rows.to_i == @source.files.size
        if %i[contact relations].include?(operation)
          subject = arguments.fetch("entity_id")
          pending[ids[subject]] = true if ids[subject]
          frontier = { subject => true }
          depth = operation == :relations ? arguments.fetch("depth", 1) : 1
          depth.times do
            following = {}
            edges.each do |path, left, right|
              next unless frontier[left] || frontier[right]
              pending[path] = true
              following[left] = following[right] = true
            end
            frontier = following
          end
        end
        records, captures, seen = [], [], {}
        bytes = 0
        until pending.empty?
          path = pending.shift.first
          next if seen[path]
          seen[path] = true
          bytes += @source.files.fetch(path).first
          raise Error if seen.size > MAX_DEPENDENCIES || bytes > MAX_PARSE
          doc = @source.document(path)
          data = doc.frontmatter
          if data["type"] == "capture" && path.start_with?("Captures/")
            captures << KnowledgeCapture::Capture.new(data: data, body: doc.body, relative_path: path)
          else
            records << KnowledgeIntelligence::RecordSnapshot.new(id: data.fetch("id"), type: data.fetch("type"),
              name: data["name"], path: path, data: data)
          end
          # Include transitive wiki targets and ID references needed by text
          # redaction and structural visibility, even for inactive records.
          values = data.values.flatten.grep(String)
          values << doc.body if memory
          values.each do |value|
            value.scan(/\[\[([^\]|#]+)(?:#[^\]|]+)?(?:\|[^\]]+)?\]\]/) do |match|
              target = paths[match.first.sub(/\.md\z/, "")]
              pending[target] = true if target && !seen[target]
            end
            value.scan(/[a-z][a-z0-9-]*_[0-9A-HJKMNP-TV-Z]{26}/) do |id|
              pending[ids[id]] = true if ids[id] && !seen[ids[id]]
            end
            pending[ids[value]] = true if ids[value] && !seen[ids[value]]
          end
        end
        @captures = captures.sort_by { |item| [item.captured_at, item.id] }.freeze
        @graph = KnowledgeIntelligence::GraphSnapshot.new(records)
        return if bytes > 4 * 1024 * 1024 || seen.size > 4096

        [@graph, @captures, seen.keys.freeze].freeze
      end
    end
    private_constant :DashboardRead

    def self.dashboard_input(root, config, operation, arguments, cache = nil)
      DashboardRead.new(vault_root: root, config_path: config).load(operation, arguments, cache)
    end
    private_class_method :dashboard_input
  end
end
