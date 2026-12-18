# frozen_string_literal: true

require_relative "agent_platform/test_support"

class IndexReadsTest < Minitest::Test
  Reads = KnowledgeSDK::IndexReads
  SECOND = "person_01K1D9VB96W7CS7F4M7K8Q2Z0C"

  def fixture
    saved = KnowledgeSDK.config_path
    override = KnowledgeSDK.instance_variable_get(:@dataset_path_override)
    KnowledgeSDK.dataset_path_override = nil
    Dir.mktmpdir do |home|
      KnowledgeSDK.config_path = File.join(home, "config.yml")
      with_schema_vault do |root|
        @root = File.realpath(root)
        @engine = create_base_entities(@root, restricted: true)
        @engine.execute(KnowledgeGraph::CreateEntity.new(entity_type: "person", attributes: {
          id: SECOND, name: "Ben", aliases: ["Ben Test"], tier: "active", sensitivity: "private",
          emails: ["BEN@example.test"], data_origin: "public"
        }))
        [SECOND, RESTRICTED_PERSON_ID].each do |target|
          @engine.execute(KnowledgeGraph::AddRelationship.new(source: PERSON_ID, predicate: "knows", target: target))
        end
        ["Ёлка café", "Something", "Secret", "Last"].each_with_index do |title, n|
          @engine.execute(KnowledgeGraph::CreateCapture.new(
            capture_id: "capture_0000000000000000000000000#{n}", kind: "idea", title: title,
            body: n.zero? ? "needle **test** foo_bar alpha-beta" : "common",
            captured_at: FIXED_TIME.iso8601, language: "en", source: "test",
            sensitivity: n == 2 ? "restricted" : "private"
          ))
        end
        @index = KnowledgeSDK::GraphIndex.new(vault_root: @root)
        @initial = @index.build
        Reads.reset_metrics!
        yield
      end
    end
  ensure
    KnowledgeSDK.config_path = saved
    KnowledgeSDK.dataset_path_override = override
  end

  def mode(value, db: KnowledgeSDK.dataset_path(@root).to_s)
    config = Reads::SCENARIOS.map { |name| [name, value] }.to_h.merge("dataset_db" => db)
    File.write(KnowledgeSDK.config_path, YAML.dump("version" => 1, "graph_reads" => { @root => config }))
  end

  def cli(*args)
    out = StringIO.new
    code = KnowledgeGraph::CLI.run(["--vault", @root, *args], out: out, err: out)
    assert_equal 0, code, out.string
    JSON.parse(out.string)
  end

  def queries
    search = KnowledgeCapture::Search.new(vault_root: @root, clock: -> { FIXED_TIME })
    results = ["елка", "cafe\u0301 alpha-beta", "needle", "ideas", "recently", "common", "Secret", "missing"].map do |q|
      search.query(q, include_ids: true)
    end
    results << cli("capture", "search", "--json", "--ids", "needle")
    results << cli("graph", SECOND)
    results << cli("search", "--ids", "Ada")
    gateway, agent = build_gateway(@root, permissions: %w[capture:read graph:read])
    [agent, AgentPlatform::AgentIdentity.new(id: "other", permissions: ["*"])].each do |actor|
      [
        ["captures.list", { "query" => "foobar" }],
        ["captures.list", { "query" => "idea", "limit" => 1 }],
        ["captures.search", { "query" => "Secret", "include_ids" => true }],
        ["entities.search", { "query" => "ben@example.test" }],
        ["entities.search", { "query" => "Ben-Test" }],
        ["entities.get", { "entity_id" => PERSON_ID }],
        ["contacts.relations", { "entity_id" => PERSON_ID, "depth" => 2 }]
      ].each do |name, args|
        result = invoke(gateway, actor, "kg.#{name}", args)
        assert result.success?, result.errors.inspect
        results << result.payload
      end
    end
    results
  end

  def test_cli_and_gateway_parity
    fixture do
      expected = queries
      assert_empty Reads.metrics
      %w[shadow indexed].each do |value|
        mode(value)
        Reads.reset_metrics!
        assert_equal expected, queries
        suffix = value == "shadow" ? "match" : "indexed"
        assert_equal Reads::SCENARIOS.map { |name| "#{name}.#{suffix}" }.sort, Reads.metrics.keys.sort, Reads.metrics.inspect
        assert_nil Reads.generation
      end
    end
  end

  def test_drift_fallback_and_recovery_gate
    fixture do
      mode("indexed")
      reader = KnowledgeGraph::GraphReader.new(vault_root: @root)
      assert_equal "Ben", reader.find(SECOND).name
      path = File.join(@root, reader.find(SECOND).relative_path)
      time = File.mtime(path)
      File.write(path, File.read(path).gsub("Ben", "Ted"))
      File.utime(time, time, path)
      assert_equal "Ted", reader.find(SECOND).name
      assert_empty reader.search("Ben")
      assert_equal 1, Reads.metrics["entity.stale"]
      gen = @index.rebuild.fetch("generation")
      file = @index.instance_variable_get(:@dir).join("#{gen}.sqlite3")
      file.binwrite("corrupt")
      assert_equal "Ted", reader.find(SECOND).name
      file.unlink
      assert_equal "Ted", reader.find(SECOND).name
      assert_equal 2, Reads.metrics["entity.fallback"]
      marker = KnowledgeSDK::StorageGate.marker(Pathname.new(@root))
      marker.dirname.mkpath
      marker.write("pending")
      assert_raises(KnowledgeSDK::StorageGate::Unavailable) { reader.find(SECOND) }
    end
  end

  def test_shadow_disagreement_and_binding
    fixture do
      mode("shadow")
      assert_equal "legacy", Reads.run(@root, :capture) { |reader| reader ? "secret" : "legacy" }
      assert_equal 10, Reads.run(@root, :capture) { |reader| reader ? raise("secret") : 10 }
      assert_equal({ "capture.mismatch" => 1, "capture.shadow_error" => 1 }, Reads.metrics)
      mode("indexed", db: "/wrong")
      assert_equal "legacy", Reads.mode(@root, :capture)
      mode("unknown")
      assert_equal "legacy", Reads.mode(@root, :identity)
      mode("indexed")
      failure = assert_raises(KnowledgeSDK::Error) do
        Reads.run(@root, :capture) do |reader|
          File.write(File.join(@root, "new.md"), "changed") if reader
        end
      end
      assert_equal "source_changed_during_read", failure.message
      assert_nil Reads.generation
    end
  end

  def test_gateway_field_policy_and_cache_rotation
    fixture do
      reader = KnowledgeGraph::GraphReader.new(vault_root: @root)
      hidden = reader.find(RESTRICTED_PERSON_ID)
      @engine.execute(KnowledgeGraph::CreateCapture.new(
        capture_id: "capture_00000000000000000000000009", title: "Graph check", kind: "note",
        body: "Visible #{hidden.link}", source: "test", captured_at: FIXED_TIME.iso8601
      ))
      @engine.execute(KnowledgeGraph::LinkCapture.new(
        capture_id: "capture_00000000000000000000000009", related_contacts: [hidden.id]
      ))
      @index.rebuild
      gateway = AgentPlatform.build(vault_root: @root, environment: "read_only", read_only_services: true,
        read_source_cache: true, dataset_engine_factory: -> { StructuredDataset::Reader.new(vault_root: @root) })
      grants = %w[graph:read capture:read]
      user = AgentPlatform::AgentIdentity.new(id: "same", permissions: grants)
      privileged = AgentPlatform::AgentIdentity.new(id: "same", permissions: grants + %w[capture:restricted graph:restricted])
      %w[legacy shadow indexed].each do |value|
        mode(value)
        [privileged, user].each do |actor|
          result = invoke(gateway, actor, "kg.captures.list", "query" => "Secret")
          assert result.success?, result.errors.inspect
          assert_equal actor == privileged ? 2 : 0, result.payload.dig("data", "items").size
        end
        gateway2, agent = build_gateway(@root, permissions: grants)
        result = invoke(gateway2, agent, "kg.captures.search", "query" => "Visible", "include_ids" => true)
        assert result.success?
        assert_equal 1, result.payload["count"]
        refute_includes JSON.generate(result.payload), hidden.id
        refute_includes JSON.generate(result.payload), "Secret Example"
        hidden_term = invoke(gateway2, agent, "kg.captures.search", "query" => "Secret")
        assert_equal 0, hidden_term.payload["count"]
        @index.rebuild
      end
      assert_equal 0, Reads.metrics["typed_capture.mismatch"]
      gateway.clear_read_sources
    end
  end

  def test_intervals_retractions_and_redirects
    fixture do
      edge = @engine.execute(KnowledgeGraph::AddRelationship.new(
        source: PERSON_ID, predicate: "friend_of", target: SECOND,
        attributes: { valid_from: "2025", valid_to: "2026-02" }
      )).entity_ids.first
      @index.rebuild
      gateway, actor = build_gateway(@root, permissions: %w[graph:read])
      check = lambda do |day|
        response = invoke(gateway, actor, "kg.contacts.relations", "as_of" => day, "entity_id" => SECOND)
        assert response.success?, response.errors.inspect
        response.payload.dig("data", "edges").map { |e| e["id"] }.include?(edge)
      end
      %w[legacy shadow indexed].each do |value|
        mode(value)
        refute check.call("2024-12-31")
        assert check.call("2025-01-01")
        assert check.call("2026-02-28")
        refute check.call("2026-03-01")
      end
      @engine.execute(KnowledgeGraph::RemoveRelationship.new(relationship_id: edge))
      @index.rebuild
      refute check.call("2026-02-01")
      assert_equal 4, Reads.metrics["relations.match"]
      assert_equal 5, Reads.metrics["relations.indexed"]
      duplicate = "person_01K1D9VB96W7CS7F4M7K8Q2Z0D"
      @engine.execute(KnowledgeGraph::CreateEntity.new(entity_type: "person", attributes: {
        id: duplicate, name: "Original Alias", tier: "active", sensitivity: "private", data_origin: "public"
      }))
      @engine.execute(KnowledgeGraph::MergeEntities.new(primary_id: PERSON_ID, secondary_id: duplicate, human_approved: true))
      @index.rebuild
      reader = KnowledgeGraph::GraphReader.new(vault_root: @root)
      assert_equal PERSON_ID, reader.find(duplicate).id
      assert_equal [PERSON_ID], reader.search(duplicate).map { |m| m[:entity].id }
    end
  end
end
