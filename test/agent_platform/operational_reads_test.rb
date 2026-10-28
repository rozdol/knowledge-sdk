# frozen_string_literal: true
require_relative "test_support"
require_relative "operational_fixture"

class OperationalReadsTest < Minitest::Test
  GRANTS = %w[orchestration:read notification:read graph:read].freeze
  def typed(root, op, args = {}, grants: GRANTS, config: nil, zone: nil, local: nil, now: OperationalFixture::NOW, **filters)
    args = args.merge(filters)
    gateway = AgentPlatform.build(vault_root: root, clock: -> { now }, environment: "read_only",
      operational_reader_factory: -> { KnowledgeOrchestration::Inventory.new(vault_root: root, schedule_path: config, execution_timezone: zone, local_time: local) })
    agent = AgentPlatform::AgentIdentity.new(id: "inventory-reader", permissions: grants)
    invoke(gateway, agent, op, args)
  end

  def payload(root, op, args = {}, **options)
    response = typed(root, op, args, **options)
    assert response.success?, response.to_h.inspect
    response.payload
  end

  def test_safe_projection_visibility_paging_history_and_no_runner_or_writes
    with_schema_vault do |root|
      with_vault do |operator|
        config = OperationalFixture.build(root, operator)
        before = OperationalFixture.bytes(root)
        refuse = ->(**_options) { flunk "inventory constructed a writer/runner" }
        KnowledgeOrchestration::Scheduler.stub(:new, refuse) do
          KnowledgeOrchestration::DurableJobManager.stub(:new, refuse) do
            KnowledgeGraph::Engine.stub(:new, refuse) do
              StructuredDataset::Engine.stub(:new, refuse) do
                scopes = payload(root, "kg.orchestration.schedules", {}, config: config)
                assert_equal "partial", scopes["status"]
                assert_equal %w[daily_review disabled_review], scopes.dig("data", "items").map { |item| item["id"] }
                daily, disabled = scopes.dig("data", "items")
                assert_nil daily["next_due"]
                assert_equal "unknown_execution_timezone", daily["next_due_status"]
                assert_nil daily["last_recorded_run"]
                assert_nil daily["worker_health"]
                assert_equal "disabled", disabled["next_due_status"]
                jobs = payload(root, "kg.orchestration.jobs")
                assert_equal %w[queued running succeeded failed cancelled], jobs.dig("data", "items").map { |item| item["status"] }
                assert_nil jobs.dig("data", "items", 0, "started_at")
                assert_equal (OperationalFixture::NOW - 50).iso8601(6), jobs.dig("data", "items", 3, "started_at")
                assert_equal "KG workflow failed", jobs.dig("data", "items", 3, "outcome")
                first = payload(root, "kg.orchestration.jobs", "limit" => 1)
                second = payload(root, "kg.orchestration.jobs", "limit" => 1, "after" => first.dig("data", "page", "after"))
                assert_equal "running", second.dig("data", "items", 0, "status")
                assert_equal first["source_version"], second["source_version"]
                notes = payload(root, "kg.notifications.list")
                assert_equal 3, notes.dig("data", "items").length
                assert notes.dig("data", "items").all? { |item| item["executable"] == false && item["source"] == "kg" }
                assert_equal 1, payload(root, "kg.notifications.list", "kind" => "digest").dig("data", "items").length
                %w[never\ expose /private/ retry_state trace_id outputs error message title].each { |forbidden| refute_includes JSON.generate([notes, jobs]), forbidden }
              end
            end
          end
        end
        assert_equal before, OperationalFixture.bytes(root)
        refute File.exist?(File.join(root, KnowledgeSDK::DATASET_PATH))
      end
    end
  end

  def test_hidden_references_and_edits_do_not_change_visible_versions
    with_schema_vault do |root|
      with_vault do |operator|
        create_base_entities(root, restricted: true)
        OperationalFixture.build(root, operator)
        original = payload(root, "kg.notifications.list")
        path = File.join(root, KnowledgeOrchestration::EventStore::RUNTIME, "notifications.jsonl")
        2.times do |index|
          KnowledgeOrchestration::AtomicFile.append_jsonl(path, { notification_id: KnowledgeOrchestration::Stable.id("notification", index), kind: "warning", timestamp: OperationalFixture::NOW.iso8601,
            message: "#{RESTRICTED_PERSON_ID} hidden #{index}" })
          assert_equal original, payload(root, "kg.notifications.list")
        end
        KnowledgeOrchestration::AtomicFile.append_jsonl(path, { notification_id: KnowledgeOrchestration::Stable.id("notification", "visible"), kind: "info", timestamp: OperationalFixture::NOW.iso8601, message: PERSON_ID })
        assert_equal 4, payload(root, "kg.notifications.list").dig("data", "items").length
        assert_equal 3, payload(root, "kg.notifications.list", {}, grants: ["notification:read"]).dig("data", "items").length
        KnowledgeOrchestration::AtomicFile.append_jsonl(path, { notification_id: KnowledgeOrchestration::Stable.id("notification", "visible"), kind: "info", timestamp: OperationalFixture::NOW.iso8601, message: PERSON_ID })
        assert_includes payload(root, "kg.notifications.list")["limitations"], "runtime_storage_invalid"
      end
    end
  end

  def test_missing_empty_malformed_symlinks_and_permissions
    with_vault do |root|
      before = OperationalFixture.bytes(root)
      %w[kg.orchestration.jobs kg.orchestration.schedules kg.notifications.list].each do |op|
        assert_equal "unavailable", payload(root, op)["status"]
      end
      assert_equal before, OperationalFixture.bytes(root)
      runtime = File.join(root, KnowledgeOrchestration::EventStore::RUNTIME)
      FileUtils.mkdir_p(File.join(runtime, "jobs"))
      File.write(File.join(runtime, "notifications.jsonl"), "")
      assert_equal "empty", payload(root, "kg.orchestration.jobs")["status"]
      assert_equal "empty", payload(root, "kg.notifications.list")["status"]
      File.write(File.join(runtime, "notifications.jsonl"), "malformed synthetic JSON")
      assert_includes payload(root, "kg.notifications.list")["limitations"], "runtime_storage_invalid"
      with_vault do |external|
        target = File.join(external, "synthetic"); File.write(target, "must not be read")
        File.symlink(target, File.join(runtime, "jobs", "workflow-job_00000000000000000000000001.json"))
        assert_includes payload(root, "kg.orchestration.jobs")["limitations"], "runtime_storage_unreadable"
      end
      %w[kg.orchestration.jobs kg.notifications.list].each do |op|
        gateway = AgentPlatform.build(vault_root: root)
        agent = AgentPlatform::AgentIdentity.new(id: "denied", permissions: ["graph:read"])
        refute gateway.discover(agent: agent).any? { |item| item["capability_id"] == op }
      end
      assert_equal "InvalidArguments", typed(root, "kg.orchestration.jobs", "status" => "retrying").errors.first["code"]
      assert_equal "InvalidArguments", typed(root, "kg.orchestration.schedules", "schedule_path" => "arbitrary").errors.first["code"]
    end
  end

  def test_next_due_conjunctive_days_dst_repeated_and_skipped_minutes_and_bound
    with_vault do |root|
      with_vault do |operator|
        config = File.join(operator, "schedules.yml")
        write = ->(cron) { File.write(config, YAML.dump({ "schedules" => [{ "id" => "test", "cron" => cron, "event_type" => "DigestRequested" }] }), mode: "w", perm: 0o600) }
        write.call("0 8 1 * 1")
        result = payload(root, "kg.orchestration.schedules", {}, config: config, zone: "Etc/UTC", local: ->(time) { time }, now: Time.utc(2026, 10, 25))
        assert_equal "2027-02-01T08:00:00Z", result.dig("data", "items", 0, "next_due")
        write.call("30 2 * * *")
        fall = ->(time) { time.getlocal(time < Time.utc(2026, 10, 25, 1) ? "+02:00" : "+01:00") }
        result = payload(root, "kg.orchestration.schedules", {}, config: config, zone: "Europe/Berlin", local: fall)
        assert_equal "2026-10-25T01:30:00Z", result.dig("data", "items", 0, "next_due")
        spring = ->(time) { time.getlocal(time < Time.utc(2026, 3, 29, 1) ? "+01:00" : "+02:00") }
        result = payload(root, "kg.orchestration.schedules", {}, config: config, zone: "Europe/Berlin", local: spring, now: Time.utc(2026, 3, 29, 0, 45))
        assert_equal "2026-03-30T00:30:00Z", result.dig("data", "items", 0, "next_due")
        probe = payload(root, "kg.orchestration.schedules", { "include_next_due" => false }, config: config, zone: "Etc/UTC", local: ->(_time) { flunk "readiness performed a cron search" })
        assert_equal "not_requested", probe.dig("data", "items", 0, "next_due_status")
        write.call("0 0 31 2 *")
        result = payload(root, "kg.orchestration.schedules", {}, config: config, zone: "Etc/UTC", local: ->(time) { time })
        assert_nil result.dig("data", "items", 0, "next_due")
        assert_equal "no_match_within_366_days", result.dig("data", "items", 0, "next_due_status")
        File.chmod(0o644, config)
        assert_includes payload(root, "kg.orchestration.schedules", {}, config: config)["limitations"], "schedule_configuration_invalid"
      end
    end
  end
end
