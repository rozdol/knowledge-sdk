# frozen_string_literal: true

# Synthetic, offline, Dataset v3 + file Runtime only. Accept no source Vault.
require "open3"
require "json"
require "pathname"
require "tmpdir"
require "find"
require "digest"
require "fileutils"
require "rbconfig"

module RC5Restore
  class Refused < StandardError; end

  # Fail closed on network shares, disk images, other volumes of the same
  # container, Fusion drives and unknown / inaccessible device topology.
  module Media
    module_function

    def capture(*args, input: "")
      output, _, status = Open3.capture3({ "LC_ALL" => "C" }, *args, stdin_data: input)
      raise Refused, "device inventory unavailable" unless status.success?
      output
    end

    def list(*args)
      plist = capture("/usr/sbin/diskutil", *args)
      JSON.parse(capture("/usr/bin/plutil", "-convert", "json", "-o", "-", "-", input: plist))
    end

    def volume(path)
      rows = capture("/bin/df", "-P", path.to_s).lines
      match = rows.last.to_s.match(%r{\A/dev/(disk\d+s\d+)\s})
      raise Refused, "expected mounted APFS volume" unless rows.size == 2 && match
      match[1]
    end

    def disk(id, containers, physical)
      matches = containers.select { |c| c.fetch("Volumes").any? { |v| v.fetch("DeviceIdentifier") == id } }
      raise Refused, "ambiguous volume" unless matches.size == 1
      stores = matches.first.fetch("PhysicalStores")
      raise Refused, "expected one physical store" unless stores.size == 1
      store = stores.first.fetch("DeviceIdentifier")
      disks = physical.select { |d| d.fetch("Partitions", []).any? { |p| p.fetch("DeviceIdentifier") == store } }
      raise Refused, "unverified physical store" unless disks.size == 1
      name = disks.first.fetch("DeviceIdentifier")
      raise Refused, "invalid physical disk" unless /\Adisk\d+\z/.match?(name) && /\A#{name}s\d+\z/.match?(store)
      [name, store, id]
    end

    def topology(source, target)
      raise Refused, "same filesystem" if source.stat.dev == target.stat.dev
      raise Refused, "macOS APFS required" unless RUBY_PLATFORM.include?("darwin")
      containers = list("apfs", "list", "-plist").fetch("Containers")
      internal = list("list", "-plist", "internal", "physical").fetch("AllDisksAndPartitions")
      external = list("list", "-plist", "external", "physical").fetch("AllDisksAndPartitions")
      a = disk(volume(source), containers, internal)
      b = disk(volume(target), containers, external)
      raise Refused, "same physical disk" if a.first == b.first
      [a, b, source.stat.dev, target.stat.dev, target.stat.ino]
    end

    def destination(path)
      dir = Pathname.new(path)
      raise Refused, "dedicated absolute directory required" unless dir.absolute? && dir.realpath == dir && !dir.symlink?
      stat = dir.stat
      unless stat.directory? && stat.uid == Process.euid && (stat.mode & 0o777) == 0o700 && dir.children.empty?
        raise Refused, "empty private directory required"
      end
      dir
    end
  end

  module_function

  # Canonical sorted [relative path, SHA256] pairs for lib and validators
  # in git archive 38f3b3860b07560f065c426bcff2b0d7e9da6efe.
  BASELINE = "d2cda2f75d693fa06f7536220473c66b5685ef40092aff6fead11a1a6eeb71d6".freeze

  def baseline!(path)
    root = Pathname.new(path).realpath
    raise Refused if root == Pathname.new(__dir__).parent.realpath
    raise Refused unless root.join("VERSION").read.strip == "18.0.0"
    files = []
    %w[lib validators].each do |prefix|
      Find.find(root.join(prefix).to_s, ignore_error: false) do |entry|
        stat = File.lstat(entry)
        next if stat.directory?
        raise Refused unless stat.file?
        files << [Pathname.new(entry).relative_path_from(root).to_s, Digest::SHA256.file(entry).hexdigest]
      end
    end
    raise Refused unless Digest::SHA256.hexdigest(JSON.generate(files.sort)) == BASELINE
    root
  end

  def snapshot(base, target)
    source = base.join("source")
    system_dir = source.join("_System")
    plugin = Pathname.new(__dir__).parent.join("plugins/personal-crm")
    FileUtils.mkdir_p(system_dir.join("Schema"))
    FileUtils.cp_r(plugin.join("schemas"), system_dir.join("Schema/Entity Types"))
    FileUtils.cp_r(plugin.join("relationship_types"), system_dir.join("Relationship Types"))
    KnowledgeSDK.config_path = base.join("config.yml").to_s
    KnowledgeSDK.configuration.save!
    db = base.join("external.sqlite3")
    StructuredDataset::Engine.new(vault_root: source, database_path: db)
    pilot = KnowledgeSDK::Storage::Pilot.new(vault_root: source, database_path: db)
    before, state = target.join("before"), base.join("state")
    plan = pilot.preflight.fetch("plan_sha256")
    hash = pilot.snapshot(before, expected: plan, writers_stopped: true).fetch("manifest_sha256")
    report = pilot.migrate(state, expected: plan, backup: before, manifest: hash, writers_stopped: true)
    raise Refused unless report.fetch("mode") == "ready"
    bus = KnowledgeOrchestration::EventBus.new(vault_root: source,
      store: KnowledgeOrchestration::EventStore.new(vault_root: source))
    bus.subscribe(id: "test") { |event| raise Refused unless event.type == "DatasetChanged" }
    session = pilot.session(state, event_bus: bus)
    session.execute(:create, "weight", operation_id: "create")
    input = { observed_at: "2026-10-25T10:00:00Z", weight_kg: 72.0 }
    session.execute(:import_rows, "weight", [input, input.merge(weight_kg: 73)], operation_id: "import")
    row = session.writer.query("weight").find { |r| r["weight_kg"] == 73 }
    session.execute(:update, "weight", row.fetch("row_id"), { weight_kg: 74 }, operation_id: "update")
    raise Refused unless session.outbox.drain.map { |e| e["delivery"]["test"] } == ["delivered"] * 3
    rows = session.writer.query("weight").sort_by { |r| r["row_id"] }
    latest = target.join("latest")
    result = pilot.return_to_legacy(state, latest: latest, writers_stopped: true)
    raise Refused unless result.fetch("mode") == "legacy"
    digest = result.fetch("latest_manifest_sha256")
    raise Refused unless pilot.verify(latest, expected: digest).fetch("status") == "ok"
    [digest, rows]
  end

  # Independently re-read all bytes after the synthetic source has gone.
  # Never load the archived config. Reject extra files and symbolic links.
  def check_tree(root, expected)
    files = expected.dup
    Find.find(root.to_s, ignore_error: false) do |entry|
      stat = File.lstat(entry)
      raise Refused unless stat.dev == root.stat.dev
      next if stat.directory?
      raise Refused unless stat.file? && stat.nlink == 1
      name = Pathname.new(entry).relative_path_from(root).to_s
      raise Refused unless files.delete(name) == Digest::SHA256.file(entry).hexdigest
    end
    raise Refused unless files.empty?
  end

  def restore(target, legacy, digest, rows)
    latest = target.join("latest")
    manifest_path = latest.join("manifest.json")
    raise Refused unless latest.lstat.directory? && manifest_path.lstat.file?
    raw = manifest_path.binread
    raise Refused unless Digest::SHA256.hexdigest(raw) == digest
    manifest = JSON.parse(raw)
    expected = manifest.fetch("files").transform_values { |v| v.fetch("sha256") }
    expected["dataset.sqlite3"] = manifest.fetch("snapshot_sha256")
    expected["manifest.json"] = digest
    check_tree(latest, expected)
    restored = target.join("restored")
    FileUtils.cp_r(latest, restored, preserve: true)
    check_tree(restored, expected)
    vault, db = restored.join("vault"), restored.join("dataset.sqlite3")
    KnowledgeSDK.config_path = target.join("unused.yml").to_s
    storage = KnowledgeSDK::Storage.new(vault_root: vault, database_path: db)
    raise Refused unless storage.status["status"] == "ok"
    env = { "KG_CONFIG" => KnowledgeSDK.config_path.to_s, "KG_DATASET_DB" => nil, "KG_VAULT" => nil }
    script = <<~'CODE'
      lib = ARGV.shift
      require File.join(lib, "knowledge_graph.rb")
      [KnowledgeGraph::ReceiptStore.instance_method(:fetch), StructuredDataset::Engine.instance_method(:insert)].each do |method|
        raise unless File.realpath(method.source_location.first).start_with?(lib + "/")
      end
      raise unless KnowledgeSDK::VERSION == "18.0.0"
      vault, db = ARGV
      args = { vault_root: vault, database_path: db }
      rows = StructuredDataset::Reader.new(**args).query("weight").sort_by { |r| r["row_id"] }
      raise unless rows == JSON.parse(STDIN.read)
      receipts = Dir.glob(".knowledge/runtime/receipts/*.json", base: vault)
      store = KnowledgeGraph::ReceiptStore.new(vault_root: vault)
      raise unless receipts.size == 4 && receipts.all? { |path| store.fetch(File.basename(path, ".json")).replayed }
      StructuredDataset::Engine.new(**args).insert("weight", observed_at: "2026-10-25T10:00:00Z", weight_kg: 76)
    CODE
    _, _, status = Open3.capture3(env, RbConfig.ruby, "-I#{legacy}/lib", "-e", script,
      legacy.join("lib").to_s, vault.to_s, db.to_s, stdin_data: JSON.generate(rows))
    raise Refused, "v18 check failed" unless status.success?
    weights = StructuredDataset::Reader.new(vault_root: vault, database_path: db).query("weight")
    raise Refused unless weights.map { |r| r["weight_kg"] }.sort == [72, 74, 76] && storage.status["status"] == "ok"
    check_tree(latest, expected)
    expected.size
  end

  def run(legacy, destination = nil)
    baseline = baseline!(legacy)
    parent = Pathname.new("/private/tmp").directory? ? "/private/tmp" : "/tmp"
    Dir.mktmpdir("kg-rc5-source-", parent) do |local|
      host = Pathname.new(local)
      media = destination ? Media.destination(destination) : host
      identity = Media.topology(host, media) if destination
      Dir.mktmpdir("kg-rc5-proof-", media.to_s) do |path|
        target = Pathname.new(path)
        raise Refused unless target.stat.dev == media.stat.dev
        digest, rows = Dir.mktmpdir("fixture-", local) { |tmp| snapshot(Pathname.new(tmp), target) }
        raise Refused if destination && Media.topology(host, media) != identity
        count = restore(target, baseline, digest, rows)
        raise Refused if destination && Media.topology(host, media) != identity
        return { status: destination ? "independent_restore_verified" : "local_rehearsal_only",
                 independent: !!destination, files: count, receipts: 4, rows: 3, manifest_sha256: digest }
      end
    end
  end
end

if $PROGRAM_NAME == __FILE__
  unless (ARGV.size == 2 && ARGV.first == "--rehearse") || (ARGV.size == 3 && ARGV.first == "--independent")
    abort "usage: rc5_restore.rb --rehearse V18 | --independent V18 EMPTY_PRIVATE_DIRECTORY"
  end
  ENV.delete("KG_VAULT")
  ENV.delete("KG_DATASET_DB")
  ENV.delete("KG_CONFIG")
  File.umask(0o077)
  require_relative "../lib/knowledge_graph"
  begin
    puts JSON.generate(RC5Restore.run(ARGV[1], ARGV[2]))
  rescue StandardError
    abort "RC5 restore refused or incomplete"
  end
end
