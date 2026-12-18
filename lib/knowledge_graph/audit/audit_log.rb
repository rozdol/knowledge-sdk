# frozen_string_literal: true

require "fileutils"
require "json"
require "pathname"
require "time"

module KnowledgeGraph
  class AuditLog
    attr_reader :path

    def initialize(vault_root:, clock: nil, id_generator: nil, actor_id: nil, run_id: nil, runtime: nil)
      @vault_root = Pathname.new(vault_root)
      @runtime = KnowledgeSDK::Runtime.reader(@vault_root, runtime)
      @writer = KnowledgeSDK::Runtime::FileWriter.new(vault_root: @vault_root)
      @path = @writer.path
      @clock = clock || -> { Time.now }
      @id_generator = id_generator || IdGenerator.new(clock: @clock)
      @actor_id = actor_id
      @run_id = run_id
    end

    def record(**arguments)
      event = prepare(**arguments)
      append(event)
      event.fetch("id")
    end

    def prepare(intent:, fingerprint:, result: nil, error: nil, rollback:, duration_ms:)
      event = {
        "id" => @id_generator.generate("audit"),
        "timestamp" => @clock.call.iso8601,
        "fingerprint" => fingerprint,
        "intent" => ReceiptStore.new(vault_root: @vault_root).intent_payload(intent),
        "intent_type" => intent.intent_type,
        "entity_ids" => result ? result.entity_ids : [],
        "result" => error ? "failure" : "success",
        "duration_ms" => duration_ms,
        "rollback" => !!rollback,
        "replayed" => result ? result.replayed : false,
        "changed_paths" => result ? result.changed_paths : [],
        "value" => result&.value,
        "run_id" => @run_id,
        "actor_id" => @actor_id
      }
      event["error"] = { "class" => error.class.name, "message" => error.message } if error
      event
    end

    def append_once(event)
      KnowledgeSDK::Runtime.file_writer!(@runtime)
      @writer.append_once(event)
    end

    def events
      each_event.to_a
    end

    def each_event
      return enum_for(__method__) unless block_given?
      @runtime.each_audit { |line| yield JSON.parse(line) }
    rescue JSON::ParserError => error
      raise AuditError, "invalid audit log #{path}: #{error.message}"
    end

    def find(event_id)
      sql = @runtime.persistent if @runtime.is_a?(KnowledgeSDK::Runtime::Files)
      if sql
        raw = sql.find(event_id)
        raise EntityNotFound, "audit event not found: #{event_id}" unless raw
        event = JSON.parse(raw)
        raise AuditError, "audit identity mismatch" unless event["id"] == event_id.to_s
        return event
      end
      events.reverse_each.find { |event| event["id"] == event_id.to_s } ||
        raise(EntityNotFound, "audit event not found: #{event_id}")
    end

    private

    def append(event)
      KnowledgeSDK::Runtime.file_writer!(@runtime)
      @writer.append(event)
    end
  end
end
