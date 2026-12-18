# frozen_string_literal: true

require_relative "../optional/dashboard/test/indexed_reads_test"

class RC5IndependentDashboardTest < IndexedReadsTest
  def self.runnable_methods
    public_instance_methods.grep(/^test_rc5_/).map(&:to_s)
  end

  def test_rc5_permissions_after_warmed_projection
    fixture do |root, _, _|
      @index.build
      2.times { assert_includes get("contacts").body, "Ada Example" }
      person = Dir.glob(File.join(root, "People/*.md")).find { |f| File.read(f).include?("Ada Example") }
      old = File.stat(person)
      File.chmod(old.mode ^ 0o040, person)
      refused
      File.chmod(old.mode, person)
      prior = File.binread(person)
      current = prior.sub("private", "restricted")
      refute_equal prior, current
      File.binwrite(person, current)
      File.utime(old.atime, old.mtime, person)
      refused
      @index.sync
      result = get("contacts")
      assert_equal 200, result.status
      refute_includes result.body, "Ada Example"
      refute_includes result.body, PERSON_ID
    end
  end

  def test_rc5_capture_renamed_during_second_session_read
    fixture do |root, _, secret|
      @index.build
      first = get("captures")
      assert_includes first.body, @id
      @cookie, = login(@app, secret)
      before = tree
      services = @app.instance_variable_get(:@bridge).gateway.instance_variable_get(:@services)
      original = services.method(:verify_index)
      file = Dir.glob(File.join(root, "Captures/**/*.md")).fetch(0)
      services.define_singleton_method(:verify_index) do |input|
        File.rename(file, file + ".deleted") if File.file?(file)
        original.call(input)
      end
      rejected = get("captures")
      assert_equal "unavailable", JSON.parse(rejected.body)["status"]
      assert_nil JSON.parse(rejected.body)["data"]
      refute_includes rejected.body, @id
      assert_equal before, tree
    end
  end

  def test_rc5_multibuffer_ordinary_and_dashboard_inventory
    with_vault do |root|
      path = Pathname.new(root)
      (1..1500).each do |i|
        name = path.join("παράδειγμα_#{i}.md")
        File.binwrite(name, "A" * (i % 23))
        File.chmod(i.even? ? 0o600 : 0o640, name)
      end
      graph = KnowledgeSDK::GraphIndex
      reference = graph.const_get(:Source).new(path)
      input = graph.const_get(:DashboardSource).new(path)
      assert_equal 1500, input.files.length
      assert_equal reference.digest, input.digest
      input.walk(root)
      sample = path.children.sort.last
      prior = File.stat(sample)
      File.binwrite(sample, "B" * prior.size)
      File.utime(prior.atime, prior.mtime, sample)
      assert_raises(graph::Error) { input.walk(root) }
    end
  end
end
