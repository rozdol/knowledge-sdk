# frozen_string_literal: true

require "digest"
require "json"
require "pathname"

module KnowledgeGraph
  class ReceiptStore
    RUNTIME_PREFIX = "#{KnowledgeSDK::RUNTIME_PATH}/".freeze

    def initialize(vault_root:, runtime: nil)
      @vault_root = Pathname.new(vault_root)
      @runtime = KnowledgeSDK::Runtime.reader(@vault_root, runtime)
      @writer = KnowledgeSDK::Runtime::FileWriter.new(vault_root: @vault_root)
    end

    def fingerprint(intent)
      Digest::SHA256.hexdigest(JSON.generate(canonical(intent.to_h)))
    end

    def fetch(fingerprint)
      raw = @runtime.receipt(fingerprint)
      return nil unless raw
      yield raw if block_given?
      data = JSON.parse(raw.dup)
      raise AuditError, "receipt identity mismatch" unless data["fingerprint"] == fingerprint
      result = data.fetch("result")
      Result.new(
        intent_type: result.fetch("intent_type"),
        entity_ids: result.fetch("entity_ids", []),
        changed_paths: result.fetch("changed_paths", []),
        value: result["value"],
        replayed: true
      )
    rescue JSON::ParserError, KeyError => error
      raise AuditError, "invalid idempotency receipt #{@vault_root.join(relative_path(fingerprint))}: #{error.message}"
    end

    def stage(transaction, fingerprint, intent, result)
      payload = {
        "fingerprint" => fingerprint,
        "intent" => intent_payload(intent),
        "result" => result_payload(result)
      }
      KnowledgeSDK::Runtime.file_writer!(@runtime)
      @writer.stage(transaction, fingerprint, JSON.pretty_generate(payload) + "\n")
    end

    def intent_payload(intent)
      attributes = intent.to_h.dup
      type = attributes.delete(:intent_type)
      { "type" => type, "params" => canonical(attributes) }
    end

    private

    def result_payload(result)
      {
        "intent_type" => result.intent_type,
        "entity_ids" => result.entity_ids,
        "changed_paths" => result.changed_paths,
        "value" => result.value
      }
    end

    def relative_path(fingerprint)
      KnowledgeSDK::Runtime::Files.receipt_path(fingerprint)
    end

    def canonical(value)
      case value
      when Hash
        value.keys.sort_by(&:to_s).each_with_object({}) do |key, result|
          result[key.to_s] = canonical(value.fetch(key))
        end
      when Array then value.map { |item| canonical(item) }
      when Time then value.iso8601
      when Date then value.iso8601
      else value
      end
    end
  end
end
