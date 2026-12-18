# frozen_string_literal: true

module KnowledgeSDK
  class SemanticIndex
    # Optional host-owned, immutable grant set. Build a new one on any
    # access change. The callback is consulted on every observation.
    class GrantSnapshot
      def initialize(grants)
        @entries = {}
        grants.each do |path, grant|
          lines = grant.fetch(:lines)
          raise ArgumentError unless lines.is_a?(Array)
          id = string(grant.fetch(:id))
          sensitivity = string(grant.fetch(:sensitivity))
          if grant.instance_of?(Hash) && grant.frozen? && lines.instance_of?(Array) && lines.frozen? &&
             id.equal?(grant[:id]) && sensitivity.equal?(grant[:sensitivity]) &&
             lines.all? { |s| s.instance_of?(String) && s.frozen? } && grant.size == 3
            @entries[string(path)] = grant
          else
            @entries[string(path)] = { id: id, sensitivity: sensitivity,
              lines: lines.map { |line| string(line) }.freeze }.freeze
          end
        end
        @entries.freeze
        @public_keys = Projection.ticket_map(@entries, false).freeze
        @private_keys = if @entries.any? { |_, g| g[:sensitivity] == "private" }
                          Projection.ticket_map(@entries, true).freeze
                        else
                          @public_keys
                        end
        freeze
      end

      def each_key
        @entries.each_key
      end

      def fetch(*args)
        @entries.fetch(*args)
      end

      def tickets(private_access)
        private_access ? @private_keys : @public_keys
      end

      private

      def string(value)
        raise ArgumentError unless value.is_a?(String)
        value.frozen? && value.instance_of?(String) ? value : String.new(value).freeze
      end
    end

    # The host grants exact visible body lines, never an entire file or directory.
    class Projection
      VERSION = "plain-lines-2".freeze
      PATH = %r{\A(Notes|Captures)/[\p{L}\p{N}_ -][\p{L}\p{N}_ .-]*\.md\z}u
      PLAIN = /\A[\p{L}\p{M}\p{N} .,!?;:()'"«»—–-]{1,1024}\z/u

      def initialize(root, grants, private_access)
        @root, @grants, @private_access = root, grants, private_access
        @identity = File.stat(root)
        @verified = {}
      end

      def call(paths = nil)
        chunks = {}
        each_chunk(paths) { |key, entry| chunks[key] = entry }
        chunks
      end

      def each_chunk(paths = nil)
        verify_root!
        allowed = @grants.call
        (paths || allowed.each_key).each do |relative|
          grant = allowed.fetch(relative, nil)
          next unless grant && PATH.match?(relative)

          raw = read(relative)
          next unless raw

          id = grant.fetch(:id)
          lines = grant.fetch(:lines)
          next unless id.is_a?(String) && grant.fetch(:sensitivity).is_a?(String)
          next unless lines.is_a?(Array) && lines.all? { |line| line.is_a?(String) }

          entries = approved(raw, relative, grant)
          next unless entries

          entries.each do |key, hash, offset|
            yield key, [id.dup.freeze, hash, lines.fetch(offset).dup.freeze, relative.dup.freeze]
          end
        end
        verify_root!
      end

      # Current grants are trusted input, never a substitute for re-reading
      # the actual source before admitting a candidate into either rank list.
      def tickets
        grants = @grants.call
        return grants.tickets(@private_access) if grants.instance_of?(GrantSnapshot)

        self.class.ticket_map(grants, @private_access)
      end

      def self.ticket_map(grants, private_access)
        result = {}
        grants.each do |relative, grant|
          sensitivity = grant.fetch(:sensitivity)
          next unless sensitivity == "normal" || (sensitivity == "private" && private_access)
          next unless PATH.match?(relative) && grant[:id].is_a?(String)

          grant.fetch(:lines).each do |line|
            next unless line.is_a?(String)
            result[token(relative, grant[:id], sensitivity, line)] = relative
          end
        end
        result
      end

      def self.token(relative, id, sensitivity, line)
        Digest::SHA256.hexdigest(JSON.generate([relative, id, sensitivity, line]))
      end

      def reset
        @verified = {}
      end

      private

      def approved(raw, relative, grant)
        document = parse(raw)
        return unless document

        data = document.frontmatter
        return unless data.fetch("record_status", "active") == "active"
        sensitivity = data.fetch("sensitivity", "private")
        return unless sensitivity == "normal" || (sensitivity == "private" && @private_access)
        return unless sensitivity == grant.fetch(:sensitivity)
        return if %w[archived deleted hidden restricted].any? { |key| data[key] }
        return if data.key?("redirect") || data.key?("redirect_to")

        id = identity(relative, document)
        return unless id && id == grant.fetch(:id)
        # Reject ambiguous Markdown, including multiline comments and collapsible blocks.
        lines = document.body.lines.map(&:chomp).reject(&:empty?)
        return unless lines.all? { |line| PLAIN.match?(line) && line == line.strip }

        lines &= grant.fetch(:lines)
        offsets = grant.fetch(:lines).each_with_index.to_h
        lines.map do |line|
          hash = Digest::SHA256.hexdigest(line).freeze
          key = self.class.token(relative, id, sensitivity, line).freeze
          [key, hash, offsets.fetch(line)]
        end
      end

      def identity(relative, document)
        data = document.frontmatter
        if relative.start_with?("Captures/")
          return unless data["type"] == "capture" && %w[inbox reviewed linked].include?(data["status"])

          capture = KnowledgeCapture::Capture.new(data: data, body: document.body, relative_path: relative)
          return capture.id if relative == "Captures/#{capture.id}.md"
        elsif data["type"] == "note" && %w[active published].include?(data.fetch("status", "active"))
          id = data["id"]
          return id if id.is_a?(String) && id.match?(/\A[a-zA-Z0-9_-]{1,128}\z/)
        end
        nil
      rescue KnowledgeCapture::InvalidCapture, ArgumentError
        nil
      end

      def parse(text)
        header = KnowledgeGraph::MarkdownDocument::FRONTMATTER.match(text)
        return unless header

        # YAML silently overwrites duplicate keys. Reject ambiguous access metadata.
        tree = Psych.parse(header[1])
        return unless tree && tree.root.is_a?(Psych::Nodes::Mapping)

        keys = tree.root.children.each_slice(2).map do |key, _|
          return unless key.is_a?(Psych::Nodes::Scalar)

          key.value
        end
        return unless keys.uniq.size == keys.size

        KnowledgeGraph::MarkdownDocument.parse(text)
      rescue Psych::Exception, KnowledgeGraph::ValidationError, ArgumentError
        nil
      end

      def same_file?(a, b)
        a.dev == b.dev && a.ino == b.ino
      end

      def verify_root!
        raise Unsafe unless @root == File.realpath(@root) && same_file?(@identity, File.stat(@root))
      end

      def read(relative)
        path = File.join(@root, relative)
        parent = File.dirname(path)
        # PATH allows exactly one directory below the canonical Vault.
        directory = File.lstat(parent)
        entry = File.lstat(path)
        return unless directory.directory? && entry.file?

        File.open(path, File::RDONLY | File::NOFOLLOW | File::NONBLOCK) do |file|
          stat = file.stat
          return unless stat.nlink == 1 && stat.file? && same_file?(entry, stat)
          return unless same_file?(directory, File.lstat(parent)) && same_file?(stat, File.lstat(path))

          size = stat.size
          return unless size.between?(1, 1_048_576)

          text = file.read(size + 1).to_s.force_encoding("UTF-8")
          return unless text.valid_encoding? && text.bytesize == size

          text
        end
      rescue SystemCallError, ArgumentError
        nil
      end
    end
  end
end
