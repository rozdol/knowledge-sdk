# frozen_string_literal: true

require_relative "matrix"

# Separate read-process RSS from fixture creation. Preserve stress graph
# cardinalities but omit unrelated Finance, lab and notification history.
if ARGV.first == "--reader"
  def profile_phase(klass, name, key)
    klass.prepend(Module.new do
      define_method(name) do |*args, &block|
        counts = Thread.current[:counts]
        return super(*args, &block) unless counts
        start = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        objects = GC.stat(:total_allocated_objects)
        result = super(*args, &block)
        counts[key] += ((Process.clock_gettime(Process::CLOCK_MONOTONIC) - start) * 1000).round(2)
        counts["#{key}_allocations"] += GC.stat(:total_allocated_objects) - objects
        result
      end
    end)
  end

  reader = KnowledgeSDK::GraphIndex.const_get(:DashboardRead)
  profile_phase(reader, :load, :load_ms)
  profile_phase(reader, :hydrate, :hydrate_ms)
  profile_phase(reader, :verify!, :recheck_ms)
  profile_phase(KnowledgeSDK::GraphIndex.const_get(:DashboardSource), :initialize, :source_ms)
  profile_phase(AgentPlatform::ReadViews, :indexed_read, :typed_ms)
  ARGV.shift
  require_relative "indexed"
else
  home = File.join("/tmp", "kg23stress." + SecureRandom.hex(12))
  Dir.mkdir(home, 0700)
  begin
    KnowledgeSDK.config_path = File.join(home, "config.yml")
    root = File.join(home, "vault")
    Dir.mkdir(root)
    size = Integer(ARGV.fetch(1, "10000"))
    DashboardPerformance.build(root, [size, size * 5, size, 2, 12, 0])
    KnowledgeSDK::GraphIndex.new(vault_root: root).build
    abort "reader failed" unless system({"KG_STRESS_FIXTURE" => home, "KG_STRESS_PROBE" => nil},
      RbConfig.ruby, "-Ilib", "-Ioptional/dashboard/lib", __FILE__, "--reader", ARGV.fetch(0, "3"), "1")
  ensure
    FileUtils.remove_entry_secure(home)
  end
end
