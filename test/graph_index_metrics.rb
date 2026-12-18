# frozen_string_literal: true

require_relative "../lib/knowledge_graph"
require "sqlite3"
require "fiddle"

def peak_mib
  raise "unsupported rusage" unless Fiddle::SIZEOF_LONG == 8
  data = "\0".b * 256
  fn = Fiddle::Function.new(Fiddle::Handle::DEFAULT["getrusage"],
                            [Fiddle::TYPE_INT, Fiddle::TYPE_VOIDP], Fiddle::TYPE_INT)
  raise "getrusage" unless fn.call(0, data).zero?
  (data.byteslice(32, 8).unpack1("l!") / (RUBY_PLATFORM.include?("darwin") ? 1048576.0 : 1024.0)).round(1)
end

def measure(name, repeats = 3, pinned: nil, parsed: nil)
  reader, writer = IO.pipe
  pid = fork do
    reader.close
    results = []
    runner = lambda do |input|
      Array.new(repeats) do
        start = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        rows = yield(input)
        elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - start
        results << [rows.size, KnowledgeSDK::GraphIndex.hash_json(rows)]
        (elapsed * 1000).round(2)
      end
    end
    times = pinned ? pinned.send(:with_snapshot, &runner) : runner.call(parsed && parsed.all)
    raise "unstable" unless results.uniq.one?
    writer.write(JSON.generate([name, times.sort[repeats / 2], peak_mib, results.first]))
    writer.close
    exit! 0
  end
  writer.close
  output = reader.read
  reader.close
  raise "probe failed" unless Process.wait2(pid).last.success?
  puts output
  JSON.parse(output).last
end
