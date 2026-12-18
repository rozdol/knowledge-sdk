# frozen_string_literal: true

require_relative "runtime/files"
require_relative "runtime/file_writer"
require_relative "runtime/inventory_files"

module KnowledgeSDK
  module Runtime
    def self.reader(root, adapter = nil)
      return Files.new(vault_root: root) unless adapter
      raise Error, "runtime scope mismatch" unless adapter.vault_root == Pathname.new(root).expand_path
      adapter
    end

    def self.file_writer!(reader)
      raise Error, "read-only runtime" unless reader.instance_of?(Files)
    end

    StorageGate.guard(Files, %i[each_audit receipt each_receipt proposal submissions events activity_usage audit_size], :@vault_root)
  end
end
require_relative "runtime/comparison"
require_relative "runtime/persistent"
require_relative "runtime/migration"
require_relative "runtime/rollback"
