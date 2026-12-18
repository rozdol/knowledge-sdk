# frozen_string_literal: true

require "openssl"
require_relative "journal_integrity"

module KnowledgeSDK
  # Small, private rehearsal queue. No subscriber executes inside a Vault,
  # SQLite, audit, event-store or queue-state critical section.
  class DatasetOutbox
    Error = KnowledgeGraph::TransactionError
    Stable = KnowledgeOrchestration::Stable
    Event = KnowledgeOrchestration::Event

    def initialize(vault_root:, directory:, key:, event_bus:)
      @root = Pathname.new(vault_root).realpath
      @dir = Pathname.new(directory).realpath
      stat = @dir.stat
      unless stat.directory? && stat.uid == Process.euid && (stat.mode & 0o077).zero? && !@dir.ascend.include?(@root)
        raise Error, "private external outbox directory required"
      end
      raise Error, "private outbox key required" unless JournalIntegrity.valid?(key)
      @key = key.dup.freeze
      @bus = event_bus
      @scope = Stable.digest(["dataset-outbox-v1", @root.to_s, @dir.to_s])
      @path = @dir.join("#{@scope}.outbox")
      verify_store!
    end

    def belongs_to?(root)
      @root == root.realpath
    end

    def prepare(proof, audit)
      verify_store!
      snapshot # Validate existing queue state before allowing the SQL commit.
      operation, dataset, _, row, = proof.fetch("result")
      change = proof["change"]
      provenance = change || Hash[proof.fetch("request").last]
      payload = { "dataset_id" => dataset, "action" => change ? change.fetch("action") : "insert" }
      payload["row_id"] = row if row
      payload["row_count"] = change["row_count"] if change && change["row_count"]
      %w[observation_id proposal_id approval_id].each do |name|
        payload[name] = provenance[name] if provenance[name]
      end
      event = Event.new(
        id: Stable.id("event", "dataset-insert", operation), type: "DatasetChanged",
        source: "structured-dataset-engine", timestamp: audit.fetch("timestamp"),
        correlation_id: audit.fetch("run_id"), trace_id: Stable.id("trace", operation),
        causation_id: nil, payload: payload
      )
      targets = @bus.matching_subscriptions(event).map(&:id)
      body = { "event" => AgentPlatform::Value.canonical(event.to_h), "targets" => targets }
      body.merge("binding" => sign(body))
    end

    def enqueue(plan)
      body = plan.reject { |key, _| key == "binding" }
      raise Error, "outbox binding mismatch" unless plan.fetch("binding") == sign(body)
      id = body.fetch("event").fetch("event_id")
      state do |entries|
        existing = entries.find { |item| item["event"]["event_id"] == id }
        if existing
          raise Error, "conflicting queued event" unless existing["event"] == body["event"] &&
            existing["targets"] == body["targets"]
          next false
        end
        entries << body.merge("attempts" => [], "sequence" => nil)
        true
      end
    end

    def verify_history!(expected)
      items = snapshot
      raise Error, "incomplete event queue" unless items.map { |i| i["event"]["event_id"] }.sort == expected.sort
      stored = @bus.store.events.group_by(&:id)
      items.each do |item|
        records = stored[item["event"]["event_id"]]
        unless records && records.size == 1 && records.first.sequence == item["sequence"] &&
               records.first.to_h == Event.from_h(item["event"]).with_sequence(item["sequence"]).to_h
          raise Error, "inconsistent event history"
        end
      end
    end

    def status
      snapshot.map do |item|
        states = item["targets"].map { |id| [id, latest(item, id) || "pending"] }.to_h
        item.reject { |name, _| name == "event" }.merge(
          "event_id" => item["event"]["event_id"], "delivery" => states
        )
      end
    end

    # One worker at a time. An interrupted or failed call stays uncertain
    # until an operator explicitly resolves that particular attempt.
    def drain
      worker do
        StorageGate.read(@root) { snapshot }.each_with_index do |item, index|
          next if item["sequence"] && item["targets"].all? { |id| latest(item, id) == "delivered" }
          verify_store!
          event = Event.from_h(item.fetch("event"))
          handlers = @bus.matching_subscriptions(event).map { |sub| [sub.id, sub.callable] }.to_h
          stored = @bus.store.append_once(event, expected_sequence: item["sequence"])
          sync_event_directories
          state { |entries| entries.fetch(index)["sequence"] = stored.sequence } unless item["sequence"]
          item["targets"].each do |id|
            next unless [nil, "retry"].include?(latest(item, id)) && handlers.key?(id)
            deliver(index, stored, id, handlers.fetch(id))
          end
        end
        status
      end
    end

    def reconcile(event_id:, attempt_id:, outcome:)
      raise Error, "expected delivered or retry" unless %w[delivered retry].include?(outcome)
      worker do
        state do |entries|
          item = entries.find { |entry| entry["event"]["event_id"] == event_id }
          attempt = item && item["attempts"].find { |entry| entry["id"] == attempt_id }
          raise Error, "no uncertain attempt" unless attempt && attempt["status"] == "unknown"
          attempt.merge!("status" => outcome, "reconciled_at" => Time.now.utc.iso8601(6))
        end
      end
    end

    private

    def verify_store!
      unless @bus.store.instance_of?(KnowledgeOrchestration::EventStore) && @bus.store.default_for?(@root)
        raise Error, "outbox requires the matching Vault event store"
      end
      @event_path = @root.join(KnowledgeOrchestration::EventStore::RUNTIME, "events.jsonl")
      @event_path.ascend do |path|
        break if path == @root
        raise Error, "unsafe event path" if path.symlink?
      end
    end

    def sync_event_directories
      @event_path.dirname.ascend do |dir|
        File.open(dir, &:fsync)
        break if dir == @root
      end
    end

    def latest(item, id)
      attempt = item["attempts"].reverse.find { |entry| entry["subscriber"] == id }
      attempt && attempt["status"]
    end

    def deliver(index, event, id, callable)
      attempt = { "id" => SecureRandom.uuid, "subscriber" => id, "status" => "unknown",
                  "started_at" => Time.now.utc.iso8601(6) }
      state { |entries| entries.fetch(index)["attempts"] << attempt }
      begin
        callable.call(event, replay: false)
        finish = { "status" => "delivered" }
      rescue StandardError => error
        finish = { "error_class" => error.class.name }
      end
      state do |entries|
        last = entries.fetch(index)["attempts"].last
        raise Error, "unexpected delivery attempt" unless last == attempt
        last.merge!(finish.merge("finished_at" => Time.now.utc.iso8601(6)))
      end
    end

    def sign(value)
      JournalIntegrity.tag(@key, Stable.json([@scope, value]))
    end

    def worker
      path = @dir.join("#{@scope}.worker")
      raise Error, "unsafe worker lock" if path.symlink?
      File.open(path, File::RDWR | File::CREAT, 0o600) do |lock|
        raise Error, "outbox worker busy" unless lock.flock(File::LOCK_EX | File::LOCK_NB)
        yield
      end
    end

    def snapshot
      entries = nil
      state do |data|
        entries = data
        false
      end
      entries
    end

    def state
      File.open(@dir) do |dir|
        dir.flock(File::LOCK_EX)
        raise Error, "unsafe outbox" if @path.symlink?
        entries = []
        if @path.exist?
          data = JSON.parse(@path.binread)
          entries = data.fetch("entries")
          raise Error, "outbox authentication failed" unless data.fetch("signature") == sign(entries)
        end
        if yield(entries)
          KnowledgeOrchestration::AtomicFile.write_json(@path, { "entries" => entries, "signature" => sign(entries) })
          dir.fsync
        end
      end
    rescue JSON::ParserError, KeyError
      raise Error, "invalid outbox"
    end
  end
end
