# frozen_string_literal: true

require_relative "../../../test/agent_platform/test_support"

class IndexedInventoryTest < Minitest::Test
  Inventory = KnowledgeSDK::GraphIndex.const_get(:DashboardInventory)
  Source = KnowledgeSDK::GraphIndex.const_get(:DashboardSource)
  IndexError = KnowledgeSDK::GraphIndex::Error

  def test_bulk_matches_portable_across_buffers
    Dir.mktmpdir do |root|
      dir = File.join(root, "Πηγές")
      Dir.mkdir(dir)
      1400.times { |i| File.write(File.join(dir, "Заметка [#{i}].md"), i.to_s) }
      File.write(File.join(dir, ".hidden.md"), "hidden")
      File.write(File.join(dir, "x.txt"), "not indexed")
      nested = File.join(dir, "nested")
      Dir.mkdir(nested)
      File.write(File.join(nested, "x.md"), "nested")
      native_entries = {}
      Inventory.new.each(dir) do |name, entry|
        next unless entry
        stat = File.lstat(File.join(dir, name))
        native_entries[name] = entry.stamp.unpack("lLq4L3Q2") == [stat.dev, 1, stat.mtime.to_i,
          stat.mtime.nsec, stat.ctime.to_i, stat.ctime.nsec, stat.uid, stat.gid, stat.mode, stat.ino, stat.size]
      end
      assert native_entries.values.all?
      assert_equal 1402, native_entries.size unless native_entries.empty?

      current = Source.new(root)
      assert_equal 1401, current.files.length
      current.walk(root)
      portable = Inventory.new
      portable.instance_variable_set(:@native, nil)
      Inventory.stub(:new, portable) do
        reference = Source.new(root)
        assert_equal current.files, reference.files
        assert_equal current.digest, reference.digest
        reference.walk(root)
      end

      file = File.join(nested, "x.md")
      old = File.stat(file)
      File.write(file, "edited")
      File.utime(old.atime, old.mtime, file)
      assert_raises(IndexError) { current.walk(root) }
      current = Source.new(root)
      File.chmod(old.mode ^ 0o100, file)
      assert_raises(IndexError) { current.walk(root) }
      current = Source.new(root)
      File.rename(file, File.join(nested, "y.md"))
      assert_raises(IndexError) { current.walk(root) }
      File.symlink(File.join(nested, "y.md"), file)
      assert_raises(IndexError) { Source.new(root) }
    end
  end

  def test_unsupported_bulk_falls_back_before_first_batch_only
    Dir.mktmpdir do |root|
      File.write(File.join(root, "a.md"), "test")
      inventory = Inventory.new
      inventory.instance_variable_set(:@native, lambda { |*_| -1 })
      names = []
      inventory.each(root) { |name, entry| names << [name, entry] }
      assert_equal [["a.md", nil]], names

      # A partially consumed directory must not restart on a different snapshot.
      first = true
      inventory.instance_variable_set(:@native, lambda do |_, _, buffer, *_|
        next -1 unless first
        first = false
        buffer.replace([48, 1, 0, 0, 0, 0, 16, 5, 0, 0].pack("L10") + "a.md\0\0\0\0")
        1
      end)
      inventory.instance_variable_set(:@buffer, "".b)
      seen = []
      assert_raises(IndexError) { inventory.each(root) { |name, _| seen << name } }
      assert_equal ["a.md"], seen
    end
  end
end
