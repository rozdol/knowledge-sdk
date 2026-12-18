# frozen_string_literal: true

require_relative "app_test"

class IndexedReadsTest < DashboardAppTest
  def self.runnable_methods
    super.grep(/test_indexed_/)
  end

  def fixture
    with_app(operator_settings: { graph_reads: "indexed" }) do |root, app, secret, settings, _|
      engine = create_base_entities(root, restricted: true)
      @id = "capture_" + "0" * 26
      engine.execute(KnowledgeGraph::CreateCapture.new(capture_id: @id, kind: "idea", title: "Test",
        body: "Synthetic body #{RESTRICTED_PERSON_ID}", source: "test", captured_at: "2026-08-06T12:00:00Z"))
      @config = settings.indexed_config
      @dir = File.join(File.dirname(@config), "graph-index-v1")
      @index = KnowledgeSDK::GraphIndex.new(vault_root: root, config_path: @config)
      @app = app
      @cookie, = login(app, secret)
      yield root, settings, secret
    end
  end

  def get(path)
    request(@app, "GET", "/api/v1/#{path}", cookie: @cookie)
  end

  def tree
    Dir.glob("#{@dir}/**/*", File::FNM_DOTMATCH).select { |p| File.file?(p) }.map do |path|
      [path, File.mtime(path), Digest::SHA256.file(path).hexdigest]
    end
  end

  def refused
    before = tree
    response = get("contacts")
    assert_equal 200, response.status, response.body
    payload = JSON.parse(response.body)
    assert_equal "unavailable", payload["status"]
    assert_nil payload["data"]
    refute_includes response.body, "Ada"
    assert_equal before, tree
  end

  def test_indexed_projection_and_no_mutation
    fixture do |root, settings, secret|
      refused
      refute File.exist?(@dir)
      @index.build
      before = tree
      direct = settings.dup
      direct.instance_variable_set(:@indexed_config, nil)
      other = KnowledgeSDK::Dashboard::App.new(direct, clock: -> { Time.utc(2026, 10, 25, 12) })
      cookie, = login(other, secret)
      ["contacts", "contacts?q=Ada", "contacts/top", "contacts/#{PERSON_ID}",
       "contacts/#{PERSON_ID}/relations", "captures", "captures?q=Synthetic", "captures/#{@id}"].each do |route|
        actual = get(route)
        expected = request(other, "GET", "/api/v1/#{route}", cookie: cookie)
        assert_equal 200, actual.status, actual.body
        a, b = [actual, expected].map { |r| JSON.parse(r.body).values_at("status", "data", "warnings", "evidence") }
        assert_equal b, a, route
        refute_includes actual.body, RESTRICTED_PERSON_ID
        refute_includes actual.body, "Secret Example"
      end
      assert_equal 404, get("contacts/#{RESTRICTED_PERSON_ID}").status
      assert_equal before, tree
      marker = KnowledgeSDK::StorageGate.marker(Pathname.new(root))
      marker.write("pending")
      assert_equal 503, get("contacts").status
    ensure
      other&.close
    end
  end

  def test_indexed_bounds_apply_before_output_filters
    fixture do |root, _, _secret|
      @index.build
      source = KnowledgeSDK::GraphIndex.const_get(:DashboardSource)
      reader = KnowledgeSDK::GraphIndex.const_get(:DashboardRead)
      { source => %i[MAX_ENTRIES MAX_BYTES MAX_FILE], reader => %i[MAX_INDEX MAX_ROWS MAX_DEPENDENCIES MAX_PARSE] }.each do |klass, names|
        names.each do |name|
          original = klass.const_get(name)
          begin
            klass.send(:remove_const, name)
            klass.const_set(name, 1)
            response = get("contacts?q=absent&limit=1")
            data = JSON.parse(response.body)
            assert_equal "unavailable", data["status"], name.to_s
            assert_nil data["data"]
          ensure
            klass.send(:remove_const, name)
            klass.const_set(name, original)
          end
        end
      end
      File.symlink(File.join(root, "People"), File.join(root, "alias"))
      refused
    end
  end

  def test_indexed_external_drift_during_projection
    fixture do |root, _, _secret|
      @index.build
      services = @app.instance_variable_get(:@bridge).gateway.instance_variable_get(:@services)
      original = services.method(:verify_index)
      services.define_singleton_method(:verify_index) do |input|
        File.write(File.join(root, "external.md"), "changed")
        original.call(input)
      end
      refused
    end
  end

  def test_indexed_distinct_sessions_and_publication
    fixture do |root, _, secret|
      @index.build
      cookies = Array.new(4) { login(@app, secret).first }
      ready, go = Queue.new, Queue.new
      clients = cookies.map do |cookie|
        Thread.new do
          ready << true
          go.pop
          request(@app, "GET", "/api/v1/contacts", cookie: cookie)
        end
      end
      clients.size.times { ready.pop }
      clients.size.times { go << true }
      clients.each do |client|
        response = client.value
        assert_equal "ok", JSON.parse(response.body)["status"]
        refute_includes response.body, RESTRICTED_PERSON_ID
      end
      old = KnowledgeSDK::GraphIndex.const_get(:DashboardRead).new(vault_root: root,
        config_path: @config).load(:contacts, {})
      @index.rebuild
      assert_raises(KnowledgeSDK::GraphIndex::Error) { old.verify! }
      assert_equal "ok", JSON.parse(get("contacts").body)["status"]
    end
  end

  def test_indexed_stale_corrupt_and_replaced
    fixture do |root, _, _secret|
      @index.build
      assert_includes get("contacts").body, "Ada Example"
      file = Dir.glob("#{root}/People/*.md").find { |f| File.read(f).include?("Ada Example") }
      old = File.stat(file)
      File.write(file, File.read(file).gsub("Ada Example", "Eve Example"))
      File.utime(old.atime, old.mtime, file)
      refused
      @index.sync
      assert_includes get("contacts").body, "Eve Example"
      pointer = Dir.glob("#{@dir}/*/current.json").fetch(0)
      db = File.join(File.dirname(pointer), JSON.parse(File.read(pointer)).fetch("active").fetch("generation") + ".sqlite3")
      File.write(db + "-wal", "bad")
      refused
      File.delete(db + "-wal")
      File.truncate(db, 100)
      refused
      File.write(pointer, "{}")
      refused
    end
  end
end
