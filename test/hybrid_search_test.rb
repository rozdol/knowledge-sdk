# frozen_string_literal: true

require_relative "semantic_index_test"

class SemanticIndexTest
  def test_explicit_hybrid_and_provenance
    note("two", "car\nvehicle", lines: %w[car vehicle])
    @index.build
    assert_equal :lexical, @index.retrieve("car")[:mode]
    result = @index.retrieve("fix car", mode: :hybrid)
    assert_equal :hybrid, result[:mode]
    assert_equal %w[two one], result[:hits].map { |h| h[:id] }
    assert_equal result, @index.retrieve("fix car", mode: :hybrid)
    source = result[:hits].first[:sources][:lexical]
    assert_equal "Notes/two.md", source[:path]
    assert_equal Digest::SHA256.hexdigest("car"), source[:sha256]
    assert_equal [:semantic], result[:hits].last[:sources].keys
    assert_raises(ArgumentError) { @index.retrieve("car", mode: :execute) }
    assert_raises(ArgumentError) { @index.retrieve("car", limit: -1) }
  end

  def test_fallback_keeps_current_lexical_hits
    [index(model: nil), @index].each do |reader|
      result = reader.retrieve("ремонт", mode: :hybrid)
      assert_equal :lexical, result[:mode]
      assert_equal "one", result[:hits].first[:id]
    end
    assert_empty files
    @index.build
    assert_equal :lexical, index(context: "other").retrieve("ремонт", mode: :hybrid)[:mode]
    note("two", "book")
    assert_equal "two", @index.retrieve("book", mode: :hybrid)[:hits].first[:id]
    assert_equal :lexical, index(model: "axes-grams-v1").retrieve("book", mode: :hybrid)[:mode]
    @index.sync
    File.open(files.grep(/vectors$/).first, "ab") { |f| f.write("x") }
    assert_equal :lexical, @index.retrieve("book", mode: :hybrid)[:mode]
  end

  def test_hybrid_revocation
    note("two", "ремонт")
    @index.build
    hits = -> { @index.retrieve("ремонт", mode: :hybrid)[:hits].map { |h| h[:id] } }
    assert_equal %w[two one], hits.call
    @grants["Notes/two.md"][:lines].clear
    assert_equal ["one"], hits.call
    model = @index.instance_variable_get(:@model)
    encode = model.method(:encode)
    model.stub(:encode, ->(s) { @grants.clear; encode.call(s) }) { assert_empty hits.call }
    assert_empty files.grep(/vectors/)
    marker = KnowledgeSDK::StorageGate.marker(Pathname.new(@vault))
    marker.dirname.mkpath
    marker.write("pending")
    assert_raises(KnowledgeSDK::StorageGate::Unavailable) { hits.call }
  end
end
