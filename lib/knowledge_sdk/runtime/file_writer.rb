# frozen_string_literal: true

module KnowledgeSDK
  module Runtime
    # Resolve the current writer on every operation. Receipt bytes stay in the original P0 write set.
    class FileWriter
      attr_reader :path

      def initialize(vault_root:)
        @root = vault_root
        @path = Pathname.new(vault_root).join(RUNTIME_PATH, "audit.jsonl")
      end

      def stage(transaction, fingerprint, bytes)
        transaction.write(Files.receipt_path(fingerprint), bytes)
      end

      # Only for a success event authenticated by the external recovery record.
      def append_once(event)
        sql = Runtime.persistent(@root)
        return sql.commit([event]) if sql
        FileUtils.mkdir_p(path.dirname)
        File.open(path, File::RDWR | File::APPEND | File::CREAT, 0o600) do |file|
          file.flock(File::LOCK_EX)
          found = false
          file.each_line do |line|
            raise KnowledgeGraph::AuditError, "incomplete audit history" unless line.end_with?("\n")
            prior = JSON.parse(line)
            next unless prior.fetch("id") == event.fetch("id")
            raise KnowledgeGraph::AuditError, "conflicting audit ID" if found || prior != event
            found = true
          end
          file.write(JSON.generate(event) + "\n") unless found
          file.flush
          file.fsync
        end
        File.open(path.dirname, &:fsync)
        event.fetch("id")
      rescue SystemCallError, JSON::ParserError, KeyError => error
        raise KnowledgeGraph::AuditError, "could not reconcile audit history (#{error.class})"
      end

      def append(event)
        sql = Runtime.persistent(@root)
        return sql.commit([event], {}, once: false) if sql
        FileUtils.mkdir_p(path.dirname)
        File.open(path, File::WRONLY | File::APPEND | File::CREAT, 0o600) do |file|
          file.flock(File::LOCK_EX)
          file.write(JSON.generate(event) + "\n")
          file.flush
          file.fsync
        ensure
          file.flock(File::LOCK_UN) rescue nil
        end
      rescue SystemCallError => error
        raise KnowledgeGraph::AuditError, "could not append audit event: #{error.message}"
      end
    end
  end
end
