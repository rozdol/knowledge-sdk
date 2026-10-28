# frozen_string_literal: true

module OperationalFixture
  NOW = Time.utc(2026, 10, 25, 0, 45)
  def self.build(root, operator)
    runtime = File.join(root, KnowledgeOrchestration::EventStore::RUNTIME)
    %w[queued running succeeded failed cancelled].each_with_index do |status, index|
      id = KnowledgeOrchestration::Stable.id("workflow-job", index)
      execution = KnowledgeOrchestration::Stable.id("workflow-run", index)
      event = KnowledgeOrchestration::Stable.id("event", index)
      KnowledgeOrchestration::AtomicFile.write_json(File.join(runtime, "jobs", "#{id}.json"), {
        job_id: id, workflow_id: "synthetic_workflow", event_id: event, status: status, progress: index < 2 ? index * 30 : 100,
        created_at: (NOW - index * 60).iso8601, updated_at: NOW.iso8601,
        retry_state: { private_details: "never expose retries" },
        error: { message: "never expose /private/synthetic/error" },
        result: index >= 2 ? { execution_id: execution, secret: "never expose results" } : nil
      })
      next if index < 2
      KnowledgeOrchestration::AtomicFile.write_json(File.join(runtime, "executions", "#{execution}.json"), {
        execution_id: execution, workflow_id: "synthetic_workflow", input_event: { event_id: event }, status: status,
        started_at: (NOW - 50).iso8601, completed_at: (NOW - 10).iso8601, outputs: { private_text: "never expose outputs" }
      })
    end
    notifications = KnowledgeOrchestration::NotificationStore.new(vault_root: root, clock: -> { NOW })
    %w[info warning digest].each do |kind|
      notifications.create(kind: kind, title: "<script>window.injected=true</script>", message: "never expose clinical or Finance text",
        source: "/private/synthetic/source", trace_id: "synthetic-trace", correlation_id: "synthetic-correlation")
    end
    protected = KnowledgeOrchestration::Stable.id("notification", "protected")
    KnowledgeOrchestration::AtomicFile.append_jsonl(File.join(runtime, "notifications.jsonl"), {
      notification_id: protected, kind: "warning", timestamp: NOW.iso8601, protected: true, message: "never expose protected item"
    })
    config = File.join(operator, "schedules.yml")
    File.write(config, YAML.dump({ "schema_version" => 1, "schedules" => [
      { "id" => "daily_review", "description" => "Synthetic daily review <script>window.injected=true</script>", "cron" => "30 2 * * *", "event_type" => "DigestRequested", "enabled" => true },
      { "id" => "disabled_review", "description" => "Synthetic disabled review", "cron" => "0 8 * * *", "event_type" => "ReminderDue", "enabled" => false },
      { "id" => "private_review", "description" => "never expose protected schedule", "cron" => "0 8 * * *", "event_type" => "ReminderDue", "payload" => { "sensitivity" => "restricted" } }
    ] }), mode: "w", perm: 0o600)
    config
  end

  def self.bytes(root)
    Dir.glob(File.join(root, "**/*"), File::FNM_DOTMATCH).select { |path| File.file?(path) }.to_h { |path| [path, File.binread(path)] }
  end
end
