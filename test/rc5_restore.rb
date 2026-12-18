# frozen_string_literal: true

require "minitest/autorun"
require "minitest/mock"
require_relative "../acceptance/rc5_restore"

class RC5RestoreTest < Minitest::Test
  Media = RC5Restore::Media
  Refused = RC5Restore::Refused

  def container(volume, *stores)
    { "Volumes" => [{ "DeviceIdentifier" => volume }],
      "PhysicalStores" => stores.map { |s| { "DeviceIdentifier" => s } } }
  end

  def physical(name, partition)
    { "DeviceIdentifier" => name, "Partitions" => [{ "DeviceIdentifier" => partition }] }
  end

  def test_exact_physical_partition_required
    internal = [physical("disk0", "disk0s2")]
    external = [physical("disk4", "disk4s1")]
    src = container("disk3s5", "disk0s2")
    dst = container("disk5s1", "disk4s1")
    assert_equal %w[disk0 disk0s2 disk3s5], Media.disk("disk3s5", [src, dst], internal)
    assert_equal %w[disk4 disk4s1 disk5s1], Media.disk("disk5s1", [src, dst], external)
    assert_raises(Refused) { Media.disk("disk3s5", [src, dst], external) }
    assert_raises(Refused) { Media.disk("disk5s1", [dst, dst], external) }
    assert_raises(Refused) { Media.disk("disk5s1", [dst], []) }
    assert_raises(Refused) { Media.disk("disk5s1", [dst], [physical("disk5", "disk4s1")]) }
    assert_raises(Refused) { Media.disk("disk5s1", [container("disk5s1", "disk0s2", "disk4s1")], external) }
    assert_raises(Refused) { Media.disk("disk5s1", [container("disk5s1")], external) }
  end

  def test_topology_requires_different_whole_disks
    skip unless RUBY_PLATFORM.include?("darwin")
    dir = Struct.new(:stat, :name)
    stat = Struct.new(:dev, :ino)
    host = dir.new(stat.new(11, 1), "disk3s5")
    target = dir.new(stat.new(12, 2), "disk5s1")
    calls = [
      { "Containers" => [container("disk3s5", "disk0s2"), container("disk5s1", "disk4s1")] },
      { "AllDisksAndPartitions" => [physical("disk0", "disk0s2")] },
      { "AllDisksAndPartitions" => [physical("disk4", "disk4s1")] }
    ]
    n = 0
    Media.stub(:list, ->(*_) { n += 1; calls[(n - 1) % 3] }) do
      Media.stub(:volume, ->(directory) { directory.name }) do
        assert_equal %w[disk4 disk4s1 disk5s1], Media.topology(host, target)[1]
        calls[0]["Containers"][1] = container("disk5s1", "disk0s3")
        calls[2]["AllDisksAndPartitions"] = [physical("disk0", "disk0s3")]
        assert_raises(Refused) { Media.topology(host, target) }
      end
    end
  end

  def test_private_destination_and_shared_filesystem
    Dir.mktmpdir do |dir|
      root = Pathname.new(dir).realpath
      dest = root.join("dest")
      dest.mkdir(0o700)
      assert_equal dest, Media.destination(dest.to_s)
      assert_raises(Refused) { Media.topology(root, dest) }
      assert_empty dest.children
      root.join("link").make_symlink(dest)
      assert_raises(Refused) { Media.destination(root.join("link")) }
      dest.chmod(0o755)
      assert_raises(Refused) { Media.destination(dest) }
      dest.chmod(0o700)
      dest.join("keep").write("preserve")
      assert_raises(Refused) { Media.destination(dest) }
      assert_equal "preserve", dest.join("keep").read
    end
  end

  def test_version_alone_is_not_the_v18_baseline
    Dir.mktmpdir do |dir|
      root = Pathname.new(dir)
      root.join("VERSION").write("18.0.0")
      root.join("lib").mkdir
      root.join("validators").mkdir
      assert_raises(Refused) { RC5Restore.baseline!(root) }
      root.join("lib/knowledge_graph.rb").write("raise")
      assert_raises(Refused) { RC5Restore.baseline!(root) }
    end
  end

  def test_manifest_and_tree_refuse_corruption
    Dir.mktmpdir do |dir|
      root = Pathname.new(dir)
      tree = root.join("latest")
      tree.mkdir
      file = tree.join("manifest.json")
      file.write("{}")
      expected = { "manifest.json" => Digest::SHA256.hexdigest("{}") }
      RC5Restore.check_tree(tree, expected)
      file.write("[]")
      assert_raises(Refused) { RC5Restore.restore(root, nil, expected.fetch("manifest.json"), []) }
      assert_raises(Refused) { RC5Restore.check_tree(tree, expected) }
      file.write("{}")
      extra = tree.join("extra")
      extra.write("x")
      assert_raises(Refused) { RC5Restore.check_tree(tree, expected) }
      extra.unlink
      extra.make_symlink(file)
      assert_raises(Refused) { RC5Restore.check_tree(tree, expected) }
      extra.unlink
      File.link(file, root.join("shared"))
      assert_raises(Refused) { RC5Restore.check_tree(tree, expected) }
      file.unlink
      assert_raises(Refused) { RC5Restore.check_tree(tree, expected) }
    end
  end
end
