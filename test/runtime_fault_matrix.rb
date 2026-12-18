# frozen_string_literal: true

require_relative "test_helper"
require "sqlite3"

class RuntimeFaultMatrix < Minitest::Test
  Runtime = KnowledgeSDK::Runtime

  def snapshot(root)
    Dir.glob("#{root}/**/*", File::FNM_DOTMATCH).sort.map do |path|
      [path, File.file?(path) && [File.mtime(path), Digest::SHA256.file(path).hexdigest]]
    end
  end

  def test_crash_and_reopen
    with_vault do |root|
      engine = KnowledgeGraph::Engine.new(vault_root: root)
      intent = KnowledgeGraph::CreateCapture.new(kind: "idea", title: "Test", body: "Synthetic body",
        source: "test", captured_at: "2026-08-06T12:00:00Z")
      engine.execute(intent)
      before = snapshot(root)
      expected = Runtime.compare(vault_root: root)
      ["CREATE TABLE audit", "INSERT INTO audit", "INSERT INTO receipts", "query_only=ON",
       "integrity_check", "SELECT seq", "SELECT fingerprint", "close"].each do |phase|
        pid = fork do
          SQLite3::Database.prepend(Module.new do
            def initialize(*args)
              super
              trace { |sql| Process.kill("KILL", Process.pid) if sql.include?(Thread.current.thread_variable_get(:phase)) }
            end

            def close
              Process.kill("KILL", Process.pid) if Thread.current.thread_variable_get(:phase) == "close"
              super
            end
          end)
          Thread.current.thread_variable_set(:phase, phase)
          Runtime.compare(vault_root: root)
          exit! 2
        end
        assert_equal Signal.list.fetch("KILL"), Process.wait2(pid).last.termsig, phase
        assert_equal expected, Runtime.compare(vault_root: root)
        assert_equal before, snapshot(root)
      end
      assert engine.execute(intent).replayed
      assert_equal 2, engine.audit_log.events.size
    end
  end
end
