# frozen_string_literal: true

require_relative "test_helper"
require_relative "../validators/personal_crm/note_pack"
require_relative "../validators/personal_crm/parse_cache"

class RC6FaultMatrix < Minitest::Test
  def test_crm_projection_interruption
    skip unless Process.respond_to?(:fork)
    stages = [[KnowledgeCRMParseCache::NotePack, :add], [KnowledgeCRMParseCache::NotePack, :attach],
              [KnowledgeCRMParseCache::Channel, :publish]]
    stages.product(%w[copy auto], %i[before after]).each do |(klass, method), mode, phase|
      with_vault do |root|
        Dir.mktmpdir do |home|
          private_dir = File.join(home, "state")
          Dir.mkdir(private_dir, 0o700)
          FileUtils.mkdir_p(root + "/Notes/Sub")
          source = root + "/Notes/Sub/a.md"
          File.write(source, "---\nx: 1\n---\nprivate")
          journal = KnowledgeSDK::FileJournal.new(directory: private_dir, key: "t" * 32)
          validator = KnowledgeGraph::ExternalValidator.new(vault_root: root, copy_strategy: mode,
            validator_path: KnowledgeSDK.root.join("validators/personal_crm/validate_vault.rb"))
          engine = KnowledgeGraph::Engine.new(vault_root: root, transaction_factory: journal, validator: validator)
          intent = KnowledgeGraph::CreateCapture.new(capture_id: "capture_" + "0" * 26,
            kind: "idea", title: "Test", body: "Synthetic body", source: "test",
            captured_at: "2026-08-06T12:00:00Z")
          pid = fork do
            ENV["TMPDIR"] = home
            klass.prepend(Module.new do
              define_method(method) do |*args|
                next super(*args) if method == :add && args.first != "Notes/Sub/a.md"
                Process.kill("KILL", Process.pid) if phase == :before
                result = super(*args)
                Process.kill("KILL", Process.pid) if phase == :after
                result
              end
            end)
            engine.execute(intent)
            exit! 1
          end
          assert_equal Signal.list.fetch("KILL"), Process.wait2(pid).last.termsig
          assert_empty Dir.glob(root + "/Captures/**/*.md")
          assert_empty Dir.glob(home + "/kg-crm-*") + Dir.glob(home + "/kg-rc6-*")
          refute engine.execute(intent).replayed
          assert engine.execute(intent).replayed
          assert_equal "---\nx: 1\n---\nprivate", File.read(source)
          assert_equal 1, KnowledgeCapture::Store.new(vault_root: root).all.size
          assert_equal 1, KnowledgeSDK::Runtime::Files.new(vault_root: root).each_receipt.count
          assert_empty Dir.children(private_dir)
        end
      end
    end
  end
end
