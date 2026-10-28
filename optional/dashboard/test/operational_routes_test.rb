# frozen_string_literal: true
require_relative "app_test"
require_relative "../../../test/agent_platform/operational_fixture"

class DashboardOperationalRoutesTest < DashboardAppTest
  def self.runnable_methods
    super.grep(/\Atest_p6_/)
  end

  def test_p6_routes_settings_visibility_dates_cursors_and_nonmutation
    with_vault do |operator|
      config = File.join(operator, "schedules.yml")
      File.write(config, "schema_version: 1\nschedules: []\n", mode: "w", perm: 0o600)
      with_app(grants: %w[graph:read orchestration:read notification:read], operator_settings: { schedule_config: config, execution_timezone: "Europe/Berlin" }) do |root, app, secret, settings, advance|
        OperationalFixture.build(root, operator)
        before = OperationalFixture.bytes(root)
        cookie, = login(app, secret)
        schedules = JSON.parse(request(app, "GET", "/api/v1/automation/schedules", cookie: cookie).body)
        assert_equal "ok", schedules["status"]
        assert_equal "Europe/Berlin", schedules.dig("data", "items", 0, "execution_timezone")
        assert_nil schedules.dig("data", "items", 0, "worker_health")
        assert_match(/Z\z/, schedules.dig("data", "items", 0, "next_due"))
        assert_equal "2026-10-26T01:30:00Z", schedules.dig("data", "items", 0, "next_due")
        first = JSON.parse(request(app, "GET", "/api/v1/automation/jobs?limit=1", cookie: cookie).body)
        cursor = first.dig("data", "page", "next_cursor")
        assert_match(/\A[A-Za-z0-9_-]{43}\z/, cursor)
        second = request(app, "GET", "/api/v1/automation/jobs?limit=1&cursor=#{cursor}", cookie: cookie)
        assert_equal "running", JSON.parse(second.body).dig("data", "items", 0, "status")
        assert_equal 409, request(app, "GET", "/api/v1/automation/jobs?limit=2&cursor=#{cursor}", cookie: cookie).status
        notes = request(app, "GET", "/api/v1/notifications?kind=digest", cookie: cookie)
        assert_equal 1, JSON.parse(notes.body).dig("data", "items").length
        refute_includes notes.body, "never expose"
        %w[/api/v1/automation/jobs?status=retrying /api/v1/notifications?kind=unknown /api/v1/automation/schedules?path=private].each do |path|
          assert_equal 422, request(app, "GET", path, cookie: cookie).status
        end
        assert_equal 404, request(app, "POST", "/api/v1/automation/jobs/anything/cancel", cookie: cookie).status
        assert_equal before, OperationalFixture.bytes(root)
        refute File.exist?(settings.dataset_path)
        # Operator config edits are read on the next request; no SDK reload/install.
        data = YAML.safe_load(File.read(config))
        data["schedules"][0]["enabled"] = false
        File.write(config, YAML.dump(data))
        assert_equal false, JSON.parse(request(app, "GET", "/api/v1/automation/schedules", cookie: cookie).body).dig("data", "items", 0, "enabled")
        # Polls never extend idle expiry.
        advance.call(1790)
        assert_equal 200, request(app, "GET", "/api/v1/notifications", { "HTTP_X_DASHBOARD_POLL" => "1" }, cookie: cookie).status
        advance.call(11)
        assert_equal 401, request(app, "GET", "/api/v1/notifications", cookie: cookie).status
      end
    end
  end

  def test_p6_overview_is_independent_denied_missing_sources_and_invalid_settings
    with_app do |root, app, secret, _settings, _advance|
      cookie, = login(app, secret)
      response = request(app, "GET", "/api/v1/dashboard/overview?as_of=2026-10-25", cookie: cookie)
      body = JSON.parse(response.body)
      assert_equal 200, response.status, response.body
      assert_equal %w[activity captures contacts notifications], body.dig("data", "widgets").keys.sort
      assert_equal "unavailable", body.dig("data", "widgets", "notifications", "status")
      assert_equal "empty", body.dig("data", "widgets", "captures", "status")
      assert_equal "partial", body["status"]
      availability = JSON.parse(request(app, "GET", "/api/v1/dashboard/availability", cookie: cookie).body)
      assert availability.dig("data", "features").select { |item| %w[calendar hermes os].include?(item["feature"]) }.all? { |item| item["reason"] == "not_connected" }
      assert_equal 422, request(app, "GET", "/api/v1/dashboard/overview?as_of=2026-02-31", cookie: cookie).status
      refute File.exist?(File.join(root, ".knowledge"))
      %w[/api/v1/automation/jobs /api/v1/automation/schedules /api/v1/notifications].each do |path|
        assert_equal "unavailable", JSON.parse(request(app, "GET", path, cookie: cookie).body)["status"]
      end
    end
    assert_raises(KnowledgeSDK::ConfigurationError) { with_app(operator_settings: { execution_timezone: "not/a/zone" }) {} }
    assert_raises(KnowledgeSDK::ConfigurationError) { with_app(operator_settings: { execution_timezone: false }) {} }
    assert_raises(KnowledgeSDK::ConfigurationError) { with_app(operator_settings: { schedule_config: false }) {} }
    assert_raises(KnowledgeSDK::ConfigurationError) { with_app(operator_settings: { schedule_config: "/tmp/missing-synthetic-schedule" }) {} }
  end
end
