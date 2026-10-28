# frozen_string_literal: true

module AgentPlatform
  class OperationalReads < ReadViews
    STATUSES = %w[queued running succeeded failed cancelled].freeze
    MINUTE_BOUND = 527_040
    CALCULATION_BOUND = 1_000_000

    def self.register(registry, services)
      { "kg.orchestration.schedules" => :schedules, "kg.orchestration.jobs" => :jobs,
        "kg.notifications.list" => :notifications }.each do |id, operation|
        registry.register(id) do |arguments, context|
          HandlerResult.new(payload: new(services, context).call(operation, arguments),
            why: "Read bounded preexisting KG operational metadata without constructing a runner or granting control authority.")
        end
      end
    end

    def call(operation, arguments)
      @args = arguments
      return unavailable("source_bound_reached") unless within_read_budget?
      @reader = @services.operational_reader(@context)
      send(operation)
    rescue KnowledgeOrchestration::InventoryUnavailable => error
      unavailable(error.code)
    rescue ArgumentError, TypeError, KeyError
      unavailable("runtime_storage_invalid")
    end

    private

    def protected?(value)
      case value
      when Hash
        value["sensitivity"] == "restricted" || value["protected"] == true || value["hidden"] == true || value["redacted"] == true || value.values.any? { |item| protected?(item) }
      when Array then value.any? { |item| protected?(item) }
      else false
      end
    end

    def permitted?(data)
      return false if protected?(data)
      # Runtime event IDs share the graph Event prefix but are not graph
      # references. Strip only typed operational headers, retaining all payloads.
      references = data.reject { |key, _| %w[job_id notification_id execution_id event_id trace_id correlation_id workflow_id].include?(key) }
      if references["input_event"].is_a?(Hash)
        references["input_event"] = references["input_event"].reject { |key, _| %w[event_id trace_id correlation_id causation_id].include?(key) }
      end
      if references["result"].is_a?(Hash)
        references["result"] = references["result"].reject { |key, _| %w[execution_id output_digest].include?(key) }
      end
      audit_references(references).all? do |id|
        if id.start_with?("capture_")
          @agent.permits?("capture:read") && @services.capture_store(@context).all.any? { |item| item.id == id && item.sensitivity != "restricted" && item.status != "deleted" }
        else
          record = raw_snapshot.record(id)
          visible?(record) && record["sensitivity"] != "restricted" && (record.type != "dataset" || @agent.permits?("dataset:read"))
        end
      end
    end

    def instant(value)
      raise ArgumentError unless value.is_a?(String) && value.match?(/\A\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d(?:\.\d{1,6})?(?:Z|[+-]\d\d:\d\d)\z/)
      Time.iso8601(value).utc.iso8601(6)
    end

    def symbolic(value)
      raise ArgumentError unless value.is_a?(String) && value.match?(/\A[a-z][a-z0-9_-]{0,99}\z/)
      value
    end

    def jobs
      items = @reader.jobs.select { |row| permitted?(row) }.map do |row|
        raise ArgumentError unless row.fetch("job_id").match?(/\Aworkflow-job_[0-9A-HJKMNP-TV-Z]{26}\z/) && STATUSES.include?(row["status"])
        progress = row.fetch("progress")
        raise ArgumentError unless progress.is_a?(Integer) && progress.between?(0, 100)
        history = @reader.execution(row.dig("result", "execution_id"))
        next if history && !permitted?(history)
        linked = history && history["workflow_id"] == row["workflow_id"] && history.dig("input_event", "event_id") == row["event_id"] && history["status"] == row["status"]
        { "id" => row["job_id"], "workflow" => symbolic(row.fetch("workflow_id")), "status" => row["status"], "progress" => progress,
          "created_at" => instant(row.fetch("created_at")), "updated_at" => instant(row.fetch("updated_at")),
          "started_at" => linked ? instant(history.fetch("started_at")) : nil,
          "completed_at" => linked ? instant(history.fetch("completed_at")) : nil,
          "outcome" => "KG workflow #{row['status']}", "source" => "kg", "worker_health" => nil }
      end.compact.select { |item| !@args["status"] || item["status"] == @args["status"] }
      items.sort_by! { |item| [item["created_at"], item["id"]] }.reverse!
      list(items, items.map { |item| item.values_at("created_at", "id") })
    end

    def notifications
      items = @reader.notifications.select { |row| permitted?(row) }.map do |row|
        id, kind = row.fetch("notification_id"), row.fetch("kind")
        raise ArgumentError unless id.is_a?(String) && id.match?(/\Anotification_[0-9A-HJKMNP-TV-Z]{26}\z/) && KnowledgeOrchestration::Notification::KINDS.include?(kind)
        { "id" => id, "kind" => kind, "timestamp" => instant(row.fetch("timestamp")),
          "label" => "KG #{kind} notification", "source" => "kg", "executable" => false }
      end.select { |item| !@args["kind"] || item["kind"] == @args["kind"] }
      # Stable keyset pages require unique logical identities. Cross-process
      # duplicate JSONL appends must not cause a cursor loop or invented counts.
      raise ArgumentError unless items.map { |item| item["id"] }.uniq.length == items.length
      items.sort_by! { |item| [item["timestamp"], item["id"]] }.reverse!
      list(items, items.map { |item| item.values_at("timestamp", "id") })
    end

    def schedules
      definitions = @reader.schedules.select { |item| permitted?(Value.mutable(item.to_h)) }.sort_by(&:id)
      items = definitions.map do |item|
        description = item.description
        raise ArgumentError if description && description.length > 1000
        { "id" => symbolic(item.id), "description" => description, "cron" => item.cron.expression, "enabled" => item.enabled,
          "source" => "kg", "execution_timezone" => @reader.execution_timezone, "last_recorded_run" => nil, "worker_health" => nil }
      end
      response = list(items, items.map { |item| [item["id"]] })
      @checks, @next_due = 0, {}
      now = @services.clock.call.utc
      response["data"]["items"] = response["data"]["items"].map do |item|
        definition = definitions.find { |candidate| candidate.id == item["id"] }
        due, state = @args.fetch("include_next_due", true) ? next_due(definition, now) : [nil, "not_requested"]
        item.merge("next_due" => due, "next_due_status" => state)
      end
      if response["data"]["items"].any? { |item| !%w[calculated disabled not_requested].include?(item["next_due_status"]) }
        response["status"] = "partial"
        response["limitations"] = ["next_due_unavailable"]
      end
      response
    end

    def next_due(definition, now)
      return [nil, "disabled"] unless definition.enabled
      return [nil, "unknown_execution_timezone"] unless @reader.execution_timezone && @reader.local_time
      @next_due[definition.cron.expression] ||= begin
        start = Time.at((now.to_i / 60 + 1) * 60).utc
        found = nil
        exhausted = false
        MINUTE_BOUND.times do |minute|
          if @checks >= CALCULATION_BOUND
            exhausted = true
            break
          end
          @checks += 1
          time = start + minute * 60
          if definition.cron.match?(@reader.local_time.call(time))
            found = time.iso8601
            break
          end
        end
        [found, found ? "calculated" : exhausted ? "calculation_bound_reached" : "no_match_within_366_days"]
      end
    end
  end
end
