# frozen_string_literal: true

require_relative "test_helper"

class RC4FaultMatrix < Minitest::Test
  def test_projection_interruption
    skip unless Process.respond_to?(:fork)
    %w[auto copy].product([1, 2], [:before, :after], ["Notes", "Notes/a/b"]).each do |mode, scan, point, folder|
      Dir.mktmpdir do |home|
        root = File.join(home, "vault")
        private_dir = File.join(home, "private")
        [root, private_dir, root + "/Notes"].each { |d| Dir.mkdir(d, 0700) }
        FileUtils.mkdir_p(File.join(root, folder))
        source = File.join(root, folder, "x.md")
        File.write(source, "untouched")
        journal = KnowledgeSDK::FileJournal.new(directory: private_dir, key: "t" * 32)
        intent = KnowledgeGraph::CreateCapture.new(capture_id: "capture_" + "0" * 26,
          kind: "idea", title: "Test", body: "Synthetic body", source: "test",
          captured_at: "2026-08-06T12:00:00Z")
        run = lambda do
          KnowledgeGraph::Engine.new(vault_root: root, transaction_factory: journal).execute(intent)
        end
        pid = fork do
          ENV["TMPDIR"] = home
          ENV["KG_VALIDATION_COPY"] = mode
          n = 0
          KnowledgeGraph::ExternalValidator::NoteInventory.prepend(Module.new do
            define_method(:signature) do
              next super() unless @path.end_with?("/" + folder)
              n += 1
              Process.kill("KILL", Process.pid) if n == scan && point == :before
              value = super()
              Process.kill("KILL", Process.pid) if n == scan && point == :after && value
              value
            end
          end)
          run.call
          exit! 1
        end
        assert_equal Signal.list.fetch("KILL"), Process.wait2(pid).last.termsig
        assert_empty Dir.glob(root + "/Captures/**/*.md")
        refute run.call.replayed
        assert run.call.replayed
        assert_equal "untouched", File.read(source)
        assert_equal 1, KnowledgeCapture::Store.new(vault_root: root).all.size
        assert_equal 1, KnowledgeSDK::Runtime::Files.new(vault_root: root).each_receipt.count
        assert_empty Dir.children(private_dir)
      end
    end
  end
end
