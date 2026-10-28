# frozen_string_literal: true
require_relative "test_support"

class ReadSourceCacheTest < Minitest::Test
  def test_overlapping_scans_share_observation_but_later_reads_scan_again
    with_schema_vault do |root|
      engine = create_base_entities(root)
      cache = AgentPlatform::ReadSourceCache.new(vault_root: root)
      original = cache.method(:scan_fingerprint)
      arrived, resume = Queue.new, Queue.new
      scans = 0
      cache.define_singleton_method(:scan_fingerprint) do
        scans += 1
        arrived << true
        resume.pop
        original.call
      end
      owner = Thread.new { cache.version }
      Timeout.timeout(10) { arrived.pop }
      waiter = Thread.new { cache.version }
      # Wait for the condition-variable waiter, not a timing-dependent sleep.
      Timeout.timeout(10) { Thread.pass until waiter.status == "sleep" }
      resume << true
      first = owner.value
      assert_same first, waiter.value
      assert_equal 1, scans
      engine.execute(KnowledgeGraph::UpdateEntity.new(entity_id: PERSON_ID, changes: { aliases: ["Fresh"] }))
      resume << true
      refute_equal first.signature, cache.version.signature
      assert_equal 2, scans
    ensure
      resume << true if resume
      owner.join if owner
      waiter.join if waiter
    end
  end

  def test_failed_scan_releases_waiters_and_a_later_scan_can_retry
    with_schema_vault do |root|
      cache = AgentPlatform::ReadSourceCache.new(vault_root: root)
      original = cache.method(:scan_fingerprint)
      arrived, resume = Queue.new, Queue.new
      fail_scan = true
      cache.define_singleton_method(:scan_fingerprint) do
        if fail_scan
          arrived << true
          resume.pop
          raise AgentPlatform::InvalidArguments, "synthetic scan failure"
        end
        original.call
      end
      read = -> { cache.version rescue $!.class }
      owner = Thread.new(&read)
      Timeout.timeout(10) { arrived.pop }
      waiter = Thread.new(&read)
      Timeout.timeout(10) { Thread.pass until waiter.status == "sleep" }
      resume << true
      assert_equal AgentPlatform::InvalidArguments, owner.value
      assert_equal AgentPlatform::InvalidArguments, waiter.value
      fail_scan = false
      assert_kind_of AgentPlatform::ReadSourceCache::Version, cache.version
    ensure
      resume << true if resume
      owner.join if owner
      waiter.join if waiter
    end
  end

  def test_content_invalidation_even_when_size_and_mtime_are_unchanged_and_clear
    with_schema_vault do |root|
      engine = create_base_entities(root)
      cache = AgentPlatform::ReadSourceCache.new(vault_root: root)
      first = cache.graph
      assert_same first, cache.graph
      path = File.join(root, first.fetch(PERSON_ID).path)
      old_time = File.mtime(path)
      # Same-length aliases; timestamps may also be preserved by external editors.
      engine.execute(KnowledgeGraph::UpdateEntity.new(entity_id: PERSON_ID, changes: { aliases: ["Eve"] }))
      File.utime(old_time, old_time, path)
      changed = cache.graph
      refute_same first, changed
      assert_equal ["Eve"], changed.fetch(PERSON_ID)["aliases"]
      assert_same changed, cache.graph
      inode = File.stat(path).ino
      File.binwrite(path, File.binread(path).sub("Eve", "Ivy"))
      File.utime(old_time, old_time, path)
      assert_equal inode, File.stat(path).ino
      in_place = cache.graph
      refute_same changed, in_place
      assert_equal ["Ivy"], in_place.fetch(PERSON_ID)["aliases"]
      cache.clear
      refute_same in_place, cache.graph
      captures = cache.captures
      assert_empty captures.all
      engine.execute(KnowledgeGraph::CreateCapture.new(capture_id: "capture_00000000000000000000000001", kind: "note",
        title: "Synthetic cached source", body: "Synthetic body.", captured_at: FIXED_TIME.iso8601, source: "test"))
      assert_equal 1, cache.captures.all.length
      assert_empty captures.all
    end
  end

  def test_same_identity_with_changed_permissions_cannot_reuse_authorized_projections
    with_schema_vault do |root|
      engine = create_base_entities(root, restricted: true)
      engine.execute(KnowledgeGraph::CreateCapture.new(capture_id: "capture_00000000000000000000000001", kind: "note",
        title: "Restricted synthetic cached Capture", body: "Restricted synthetic body.", sensitivity: "restricted",
        captured_at: FIXED_TIME.iso8601, source: "test"))
      gateway = AgentPlatform.build(vault_root: root, environment: "read_only", read_only_services: true,
        read_source_cache: true, dataset_engine_factory: -> { StructuredDataset::Reader.new(vault_root: root) })
      grants = %w[graph:read capture:read]
      admin = AgentPlatform::AgentIdentity.new(id: "same-reader", permissions: grants + %w[graph:restricted capture:restricted])
      reader = AgentPlatform::AgentIdentity.new(id: "same-reader", permissions: grants)
      2.times do
        assert_includes invoke(gateway, admin, "kg.contacts.list").payload.dig("data", "items").map { |item| item["id"] }, RESTRICTED_PERSON_ID
        refute_includes invoke(gateway, reader, "kg.contacts.list").payload.dig("data", "items").map { |item| item["id"] }, RESTRICTED_PERSON_ID
        assert_equal 1, invoke(gateway, admin, "kg.captures.list").payload.dig("data", "items").length
        assert_empty invoke(gateway, reader, "kg.captures.list").payload.dig("data", "items")
      end
      refute File.exist?(File.join(root, KnowledgeSDK::DATASET_PATH))
      gateway.clear_read_sources
    end
  end

  def test_inflight_old_capture_projection_cannot_be_published_under_a_new_content_version
    with_schema_vault do |root|
      engine = create_base_entities(root)
      capture = lambda do |suffix|
        engine.execute(KnowledgeGraph::CreateCapture.new(capture_id: "capture_#{suffix.rjust(26, '0')}", kind: "note",
          title: "Synthetic overlapping read #{suffix}", body: "Synthetic body.", captured_at: FIXED_TIME.iso8601, source: "test"))
      end
      capture.call("1")
      gateway = AgentPlatform.build(vault_root: root, environment: "read_only", read_only_services: true,
        read_source_cache: true, dataset_engine_factory: -> { StructuredDataset::Reader.new(vault_root: root) })
      agent = AgentPlatform::AgentIdentity.new(id: "overlap-reader", permissions: %w[graph:read capture:read])
      services = gateway.instance_variable_get(:@services)
      original = services.method(:visible_snapshot)
      arrived, resume = Queue.new, Queue.new
      services.define_singleton_method(:visible_snapshot) do |context, source, tag: "graph", &block|
        if tag == "captures" && Thread.current[:p7_old_capture]
          arrived << true
          resume.pop
        end
        original.call(context, source, tag: tag, &block)
      end
      old = Thread.new do
        Thread.current[:p7_old_capture] = true
        invoke(gateway, agent, "kg.captures.list")
      end
      Timeout.timeout(10) { arrived.pop }
      capture.call("2")
      # Advance the shared graph/content cache without building a new Capture
      # projection. The old request must retain its own input-version key.
      assert invoke(gateway, agent, "kg.contacts.list").success?
      resume << true
      assert_equal 1, old.value.payload.dig("data", "items").length
      assert_equal 2, invoke(gateway, agent, "kg.captures.list").payload.dig("data", "items").length
    ensure
      resume << true if resume
      old.join if old
    end
  end

  def test_cache_refuses_oversized_consumed_markdown_without_caching_it
    with_schema_vault do |root|
      cache = AgentPlatform::ReadSourceCache.new(vault_root: root)
      File.write(File.join(root, "oversized-synthetic.md"), "x" * (32 * 1024 * 1024))
      assert_raises(AgentPlatform::InvalidArguments) { cache.graph }
    end
  end
end
