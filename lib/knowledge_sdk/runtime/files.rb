# frozen_string_literal: true

require "pathname"
require "json"
require "fileutils"

module KnowledgeSDK
  module Runtime
    class Error < KnowledgeSDK::Error; end

    # A retry may fail before succeeding. Only successes justify a receipt.
    class HistoryCheck
      def initialize
        @successes = {}
        @ids = {}
      end

      def event(data)
        raise Error unless data.is_a?(Hash) && %w[success failure].include?(data["result"])
        key, type, id = data.values_at("fingerprint", "intent_type", "id")
        raise Error unless key.is_a?(String) && Files::FINGERPRINT.match?(key)
        raise Error unless id.is_a?(String) && !id.empty? && !@ids.key?(id)
        @ids[id] = true
        raise Error unless type.is_a?(String) && !type.empty?
        return unless data["result"] == "success"

        raise Error unless (@successes[key] ||= type) == type
      end

      def receipt(key, data)
        type = @successes.delete(key)
        unless type && data.is_a?(Hash) && data["fingerprint"] == key &&
               data["result"].is_a?(Hash) && data["result"]["intent_type"] == type
          raise Error, "unmatched receipt"
        end
      end

      def complete!
        raise Error, "missing receipt" unless @successes.empty?
      end
    end

    # Logical reads only. Consumers never need to enumerate runtime directories.
    class Files
      attr_reader :vault_root, :audit_path
      FINGERPRINT = /\A[0-9a-f]{64}\z/.freeze
      PROPOSALS = %w[proposals approvals submissions].freeze

      def initialize(vault_root:, history: nil)
        @vault_root = Pathname.new(vault_root).expand_path
        @root = @vault_root.join(RUNTIME_PATH)
        @history = history
        @audit_path = (history || @root).join("audit.jsonl")
      end

      def self.receipt_path(fingerprint)
        raise KnowledgeGraph::AuditError, "invalid receipt fingerprint" unless FINGERPRINT.match?(fingerprint)
        "#{RUNTIME_PATH}/receipts/#{fingerprint}.json"
      end

      def each_audit
        return enum_for(__method__) unless block_given?
        sql = persistent
        return sql.each_audit { |row| yield row } if sql
        path = checked(@audit_path)
        return unless path.file?
        open_input(path) do |file|
          file.flock(File::LOCK_SH)
          file.each_line { |line| yield line }
        end
        nil
      end

      def receipt(fingerprint)
        Files.receipt_path(fingerprint)
        sql = persistent
        return sql.receipt(fingerprint) if sql
        path = checked((@history || @root).join("receipts", "#{fingerprint}.json"))
        open_input(path, &:read) if path.file?
      end

      def each_receipt
        return enum_for(__method__) unless block_given?
        sql = persistent
        return sql.each_receipt { |key, row| yield key, row } if sql
        folder = checked((@history || @root).join("receipts"))
        return unless folder.directory?
        folder.children.sort.each do |path|
          key = path.basename(".json").to_s
          next unless path.extname == ".json" && FINGERPRINT.match?(key)
          yield key, receipt(key)
        end
        nil
      end

      def proposal(kind, id)
        raise Error, "invalid runtime input" unless PROPOSALS.include?(kind) && /\A[a-z][a-z0-9-]*_[0-9A-HJKMNP-TV-Z]{26}\z/.match?(id)
        read_optional(@root.join("extraction", kind, "#{id}.json"))
      end

      def submissions
        proposal_files("submissions").map { |path| open_input(path, &:read) }
      end

      def events
        path = checked(@root.join("orchestration", "events.jsonl"))
        KnowledgeOrchestration::AtomicFile.read_jsonl(path, error_class: KnowledgeOrchestration::InvalidEvent)
          .map { |event| KnowledgeOrchestration::Event.from_h(event) }.sort_by(&:sequence).freeze
      end

      # Same logical inputs as v18. Never bill receipts or unrelated runtime
      # data to Activity, and include proposals even if filtering hides them.
      def activity_usage
        size = audit_size
        paths = [@root.join("orchestration", "events.jsonl")].select { |path| checked(path).file? }
        PROPOSALS.each { |kind| paths.concat(proposal_files(kind)) }
        [paths.size + (size ? 1 : 0), paths.sum(&:size) + size.to_i]
      end

      def persistent
        Runtime.persistent(@vault_root) unless @history
      end

      def audit_size
        sql = persistent
        return sql.size if sql
        path = checked(@audit_path)
        path.size if path.file?
      end

      private

      def proposal_files(kind)
        folder = checked(@root.join("extraction", kind))
        return [] unless folder.directory?
        folder.children.select { |p| File.fnmatch?("proposal_*.json", p.basename.to_s) }.sort.map { |p| checked(p) }
      end

      def read_optional(path)
        open_input(path, &:read) if checked(path).file?
      end

      def checked(path)
        current = path
        until current == @vault_root
          raise Error, "unsafe runtime input" if current.symlink? || current.root?
          current = current.parent
        end
        path
      end

      def open_input(path)
        flags = File::RDONLY | File::BINARY
        flags |= File::NOFOLLOW if defined?(File::NOFOLLOW)
        File.open(path, flags) do |file|
          file.binmode
          raise Error, "unsafe runtime input" unless file.stat.file?
          yield file
        end
      end
    end
  end
end
