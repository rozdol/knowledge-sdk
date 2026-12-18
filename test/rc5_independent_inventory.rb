# frozen_string_literal: true

require_relative "test_helper"
require "timeout"

class RC5IndependentInventoryTest < Minitest::Test
  Index = KnowledgeSDK::GraphIndex
  Dashboard = Index.const_get(:DashboardSource)

  def test_bounded_binary_reads
    with_vault do |root|
      reader = Dashboard.new(Pathname.new(root))
      file = File.join(root, "text.md")
      ["".b, "\r\n\xFF\x00".b, ("Ω" * 32769).b].each do |data|
        File.binwrite(file, data)
        assert_equal data, reader.read_file(file, data.bytesize)
        assert_raises(Index::Error) { reader.read_file(file, data.bytesize + 1) }
        assert_raises(Index::Error) { reader.read_file(file, data.bytesize - 1) } unless data.empty?
      end
      if defined?(File::NOFOLLOW)
        File.symlink(file, file + ".link")
        assert_raises(SystemCallError) { reader.read_file(file + ".link", File.size(file)) }
      end
      if File.respond_to?(:mkfifo) && defined?(File::NONBLOCK)
        File.mkfifo(file + ".fifo", 0o600)
        Timeout.timeout(2) do
          assert_raises(SystemCallError, Index::Error) { reader.read_file(file + ".fifo", 1) }
        end
      end
    end
  end

  def test_path_order_matches_original_v1_digest
    with_schema_vault do |root|
      %w[Zebra β α А Б 1 11 2 02 z a].each do |name|
        File.binwrite(File.join(root, "#{name}.md"), name)
      end
      path = Pathname.new(root)
      source = Index.const_get(:Source).new(path)
      access = []
      source.walk(path) do |_filename, relative, _system, stat|
        access << [relative, stat.mode, stat.uid, stat.gid]
      end
      v1 = Index.hash_json([source.settings, source.files.sort, access.sort])
      assert_equal v1, source.digest
      assert_equal v1, Dashboard.new(path).digest
    end
  end
end
