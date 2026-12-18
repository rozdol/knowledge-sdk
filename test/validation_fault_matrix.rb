# frozen_string_literal: true

require_relative "test_helper"

class ValidationFaultMatrix < Minitest::Test
  Candidate = KnowledgeGraph::ExternalValidator::Candidate
  Transaction = KnowledgeGraph::Transaction

  def run_write
    engine = KnowledgeGraph::Engine.new(vault_root: @root, transaction_factory: @factory)
    engine.register(KnowledgeGraph::ArchiveEntity) do |_, context|
      context.transaction.write("note.md", "after")
      "ok"
    end
    engine.execute(KnowledgeGraph::ArchiveEntity.new(entity_id: "person_1"))
  end

  def test_kill_validation
    skip unless Process.respond_to?(:fork)
    %w[copy auto].product([
      [Candidate, :copy], [Transaction, :materialize_to], [Open3.singleton_class, :capture3],
      [Candidate, :verify!], [Transaction, :commit], [Transaction, :atomic_write]
    ], [:before, :after]).each do |mode, (target, method), point|
      Dir.mktmpdir do |home|
        @root = File.join(home, "vault")
        private_dir = File.join(home, "private")
        [@root, private_dir].each { |path| Dir.mkdir(path, 0o700) }
        @factory = KnowledgeSDK::FileJournal.new(directory: private_dir, key: "t" * 32)
        note = File.join(@root, "note.md")
        human = File.join(@root, "human.md")
        File.write(note, "before")
        File.write(human, "unchanged")
        pid = fork do
          ENV["TMPDIR"] = home
          ENV["KG_VALIDATION_COPY"] = mode
          target.prepend(Module.new do
            define_method(method) do |*args, &block|
              Process.kill("KILL", Process.pid) if point == :before
              result = super(*args, &block)
              Process.kill("KILL", Process.pid) if point == :after
              result
            end
          end)
          run_write
          exit! 1
        end
        assert_equal Signal.list.fetch("KILL"), Process.wait2(pid).last.termsig, [mode, method, point].inspect
        assert_equal "before", File.read(note) unless %i[commit atomic_write].include?(method)
        Dir.glob(File.join(home, "knowledge-graph-candidate-*")).each do |dir|
          assert_equal 0, File.stat(dir).mode & 0o077
        end
        assert_equal(method == :commit && point == :after, !!run_write.replayed)
        assert run_write.replayed
        assert_equal "after", File.read(note)
        assert_equal "unchanged", File.read(human)
        assert_empty Dir.children(private_dir)
        assert_equal 1, Dir.glob(File.join(@root, ".knowledge/runtime/receipts/*.json")).size
      end
    end
  end
end
