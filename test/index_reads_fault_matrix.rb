# frozen_string_literal: true

# Separate from the normal suite. Only kill the synthetic worker process.
require_relative "index_reads_test"

class IndexReadsTest
  def test_read_matrix
    fixture do
      expected = queries
      directory = @index.instance_variable_get(:@dir)
      pointer = directory.join("current.json")
      %w[shadow indexed].each do |value|
        mode(value)
        [:missing, :manifest, :checksum, :stale, :permissions, :sidecar].each do |fault|
          active = directory.join("#{@index.verify.fetch('generation')}.sqlite3")
          extra = Pathname.new(@root).join("new.md")
          sidecar = Pathname.new(active.to_s + "-journal")
          case fault
          when :missing then active.unlink
          when :manifest then pointer.write("broken")
          when :checksum then active.binwrite("damaged")
          when :stale then extra.write("external change")
          when :permissions then active.chmod(0644)
          when :sidecar then sidecar.write("synthetic")
          end
          Reads.reset_metrics!
          assert_equal expected, queries
          outcome = fault == :stale ? "stale" : "fallback"
          assert_equal Reads::SCENARIOS.map { |name| "#{name}.#{outcome}" }.sort, Reads.metrics.keys.sort
          extra.unlink if extra.exist?
          sidecar.unlink if sidecar.exist?
          @index.rebuild
        end
        [:before, :after].each do |stage|
          original = @index.verify
          pid = fork do
            File.singleton_class.prepend(Module.new do
              define_method(:rename) do |from, to|
                commit = to == pointer
                Process.kill("KILL", Process.pid) if commit && stage == :before
                super(from, to).tap { Process.kill("KILL", Process.pid) if commit && stage == :after }
              end
            end)
            @index.rebuild
            exit! 1
          end
          assert_equal Signal.list["KILL"], Process.wait2(pid).last.termsig
          assert_equal stage == :before, @index.verify == original
          Reads.reset_metrics!
          assert_equal expected, queries
          suffix = value == "shadow" ? "match" : "indexed"
          assert_equal Reads::SCENARIOS.map { |name| "#{name}.#{suffix}" }.sort, Reads.metrics.keys.sort
        end
      end
      mode("legacy")
      Reads.reset_metrics!
      assert_equal expected, queries
      assert_empty Reads.metrics
    end
  end
end
