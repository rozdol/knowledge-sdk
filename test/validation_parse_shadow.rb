# frozen_string_literal: true

require_relative "../lib/knowledge_graph"
require_relative "../validators/capture_validator"
require "tmpdir"

# Model two passes in one process. Production validators have separate heaps.
module ShadowYaml
  def safe_load(*args, **kw)
    fresh = kw.empty? ? super(*args) : super(*args, **kw)
    return fresh unless @cache
    key = [args, kw]
    if @cache.key?(key)
      raise "parse discrepancy" unless @cache.fetch(key) == fresh
      @hits += 1
    end
    @cache[key] = fresh
    fresh
  end

  def compare_passes
    @cache = {}
    @hits = 0
    yield
    raise "unexpected reuse" unless @hits == 299 && @cache.size == 301
    puts "299 unchanged, 1 invalidated, 0 mismatches"
  ensure
    @cache = nil
  end
end

Dir.mktmpdir do |home|
  KnowledgeSDK.config_path = File.join(home, "config.yml")
  root = Pathname.new(home).join("synthetic")
  folder = root.join("Captures")
  folder.mkpath
  seed = "capture_" + "0" * 26
  KnowledgeGraph::Engine.new(vault_root: root).execute(KnowledgeGraph::CreateCapture.new(
    capture_id: seed, kind: "idea", title: "Test", body: "Synthetic body",
    source: "test", captured_at: "2026-08-06T12:00:00Z"
  ))
  path = folder.join("#{seed}.md")
  content = path.read
  1.upto(299) do |i|
    id = "capture_" + i.to_s.rjust(26, "0")
    folder.join("#{id}.md").write(content.gsub(seed, id))
  end
  YAML.singleton_class.prepend(ShadowYaml)
  YAML.compare_passes do
    raise "fixture" unless KnowledgeCaptureValidator.validate(root).empty?
    path.write(content.sub(/^sensitivity:.*$/, "sensitivity: invalid"))
    raise "expected invalid sensitivity" unless KnowledgeCaptureValidator.validate(root).any? { |e| e.include?("sensitivity") }
  end
end
