# frozen_string_literal: true

require "base64"
require "json"
require "openssl"
require "securerandom"
require_relative "journal_integrity"

module KnowledgeSDK
  # Experimental factory for isolated Engine sessions. The caller
  # supplies private, stable state and a secret independent of Vault contents.
  class FileJournal
    Error = KnowledgeGraph::TransactionError

    def initialize(directory:, key:, insert_log: nil, outbox: nil, operations: false, enabled: nil)
      @enabled = enabled
      @operations = operations
      @outbox = outbox
      raise Error, "outbox requires an insert log" if outbox && !insert_log
      @insert_log = insert_log
      @directory = Pathname.new(directory).realpath
      stat = @directory.stat
      raise Error, "private journal directory required" unless stat.directory? &&
        stat.uid == Process.euid && (stat.mode & 0o077).zero?
      raise Error, "journal key must contain at least 32 bytes" unless JournalIntegrity.valid?(key)

      @key = key.dup.freeze
    end

    def call(root)
      root = Pathname.new(root).realpath
      raise Error, "journal must be outside Vault" if @directory.ascend.include?(root)

      raise Error, "different Dataset Vault" if @insert_log && !@insert_log.belongs_to?(root)
      raise Error, "different outbox Vault" if @outbox && !@outbox.belongs_to?(root)
      record = Record.new(@directory, @key, root, @insert_log, @outbox, @operations, @enabled)
      KnowledgeGraph::Transaction.new(vault_root: root, journal: record)
    end

    class Record
      attr_reader :insert_log, :outbox, :operations

      def initialize(directory, key, root, insert_log, outbox, operations, enabled)
        @enabled = enabled
        @operations = operations
        @outbox = outbox
        @insert_log = insert_log
        @key = key
        @identity = Digest::SHA256.hexdigest(root.to_s)
        @root = root
        @marker = StorageGate.marker(root)
        @path = directory.join("#{@identity}.journal")
      end

      def check_marker!
        raise Error, "storage session disabled" if @enabled && !@enabled.call
        @marker.ascend do |path|
          break if path == @root
          raise StorageGate::Unavailable if path.symlink?
        end
        return unless @marker.exist?
        unless pending? && @marker.file? && @marker.size == 64 && @marker.binread == sign(@path.to_s)
          raise StorageGate::Unavailable
        end
      end

      def pending?
        @path.exist? || @path.symlink?
      end

      def prepare(entries, fingerprint, audit = nil)
        raise Error, "pending file recovery" if pending?
        @plan = { "format" => 1, "vault" => @identity, "operation_id" => SecureRandom.uuid,
                  "intent" => fingerprint, "entries" => entries, "decision" => "prepared" }
        @plan.merge!("format" => 5, "audit" => audit) if audit
        publish
        sync
        mark_pending
      end

      def prepare_insert(entries, fingerprint, proof, audit)
        raise Error, "pending file recovery" if pending?
        @plan = { "format" => 2, "vault" => @identity, "operation_id" => proof.fetch("result").first,
                  "intent" => fingerprint, "entries" => entries, "decision" => "insert",
                  "proof" => proof, "audit" => audit }
        if @outbox && !audit.fetch("replayed")
          @plan["format"] = 3
          @plan["delivery"] = @outbox.prepare(proof, audit)
        end
        publish
        sync
        mark_pending
      end

      def prepare_operation(entries, fingerprint, proof, audit)
        raise Error, "pending operation" if pending?
        @plan = { "format" => 4, "vault" => @identity, "operation_id" => proof.fetch("result").first,
                  "intent" => fingerprint, "entries" => entries, "decision" => "operation",
                  "proof" => proof, "audit" => audit }
        @plan["delivery"] = @outbox.prepare(proof, audit) if @outbox && proof["change"]
        publish
        sync
        mark_pending
      end

      def decide
        @plan["decision"] = "committed"
        publish
        # The rename is the decision point. Sync only after Transaction
        # has left the rollback branch.
      end

      def read
        raise Error, "unsafe journal" if @path.symlink? || !@path.file?
        signature, payload = @path.binread.split("\n", 2)
        raise Error, "journal authentication failed" unless payload && signature == sign(payload)
        data = JSON.parse(payload)
        file = [1, 5].include?(data["format"]) && %w[prepared committed].include?(data["decision"])
        coordinated = data["format"] == 2 || (data["format"] == 3 && @outbox && data["delivery"])
        insert = coordinated && data["decision"] == "insert" && @insert_log
        operation = data["format"] == 4 && data["decision"] == "operation" && @operations &&
                    @insert_log && (!data["delivery"] || @outbox)
        raise Error, "incompatible journal" unless data["vault"] == @identity && (file || insert || operation)
        data
      end

      def clear
        sync
        check_marker!
        if @marker.exist?
          @marker.delete
          File.open(@marker.dirname, &:fsync)
        end
        @path.delete
        sync
      end

      private

      def mark_pending
        check_marker!
        FileUtils.mkdir_p(@marker.dirname)
        Tempfile.create([".pending", ".tmp"], @marker.dirname.to_s) do |file|
          file.write(sign(@path.to_s))
          file.flush
          file.fsync
          file.close
          File.rename(file.path, @marker)
        end
        @marker.dirname.ascend do |dir|
          File.open(dir, &:fsync)
          break if dir == @root
        end
      end

      def sync
        File.open(@path.dirname, &:fsync)
      end

      def sign(payload)
        JournalIntegrity.tag(@key, payload)
      end

      def publish
        payload = JSON.generate(@plan)
        Tempfile.create([".kg-", ".pending"], @path.dirname.to_s) do |file|
          file.binmode
          file.write("#{sign(payload)}\n")
          file.write(payload)
          file.flush
          file.fsync
          file.close
          File.rename(file.path, @path)
        end
      end
    end
  end
end
