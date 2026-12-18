# frozen_string_literal: true

require_relative "graph_index_metrics"

[1000, 5000].each do |size|
  Dir.mktmpdir do |home|
    KnowledgeSDK.config_path = File.join(home, "config.yml")
    root = Pathname.new(home).join("synthetic")
    dir = root.join("Captures")
    dir.mkpath
    ids = Set.new
    size.times do |n|
      id = "capture_" + n.to_s.rjust(26, "0")
      ids << id
      dir.join("#{id}.md").write(<<~MD)
        ---
        id: #{id}
        type: capture
        kind: idea
        title: "Тема #{n} ёлка"
        captured_at: "2026-08-06T12:00:00Z"
        created_by: user
        review_state: unreviewed
        status: inbox
        sensitivity: private
        source: test
        language: ru
        ---
        alpha-beta café #{n.zero? ? "needle" : "common"}
      MD
    end
    index = KnowledgeSDK::GraphIndex.new(vault_root: root)
    puts "captures=#{size}"
    measure("build", 1) { [index.build.fetch("status")] }
    puts "bytes=#{Dir.glob("#{home}/graph-index-v1/*/*.sqlite3").sum { |p| File.size(p) }}"
    store = KnowledgeCapture::Store.new(vault_root: root)
    search = KnowledgeCapture::Search.new(vault_root: root)
    ["needle", "елка cafe\u0301 alpha-beta"].each do |q|
      legacy = lambda { |records| search.typed_matches(captures: records, query: q).map { |c,s| [c.id,s] } }
      expected = measure("markdown") { legacy.call(store.all) }
      actual = measure("verified") do
        index.send(:with_snapshot) { |snapshot| snapshot.capture_matches(q, full_access_ids: ids) }
      end
      raise "parity" unless expected == actual
      raise "memory parity" unless expected == measure("parsed", parsed: store) { |records| legacy.call(records) }
      raise "pinned parity" unless expected == measure("pinned", pinned: index) { |snap|
        snap.capture_matches(q, full_access_ids: ids)
      }
    end
  end
end
