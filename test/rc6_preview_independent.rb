# frozen_string_literal: true

require_relative "test_helper"

class RC6PreviewIndependent < Minitest::Test
  Validator = KnowledgeGraph::ExternalValidator
  Inventory = Validator::NoteInventory
  Gate = KnowledgeSDK::StorageGate

  def setup
    skip "Darwin preview only" unless RUBY_PLATFORM.include?("darwin")
    @home = Dir.mktmpdir
    @previous = KnowledgeSDK.config_path
    KnowledgeSDK.config_path = File.join(@home, "config.yml")
    @root = File.join(@home, "root")
    @notes = File.join(@root, "Notes")
    @private = File.join(@home, "private")
    FileUtils.mkdir_p(@notes)
    Dir.mkdir(@private, 0700)
    192.times { |i| File.write(File.join(@notes, "#{i}.md"), "before") }
    @source = File.join(@notes, "1.md")
    @factory = KnowledgeSDK::FileJournal.new(directory: @private, key: "t" * 32)
    @validator = Validator.new(vault_root: @root, validator_path: KnowledgeSDK.root.join("validators/generic/validate_vault.rb"))
    @engine = KnowledgeGraph::Engine.new(vault_root: @root, transaction_factory: @factory, validator: @validator)
    @intent = KnowledgeGraph::CreateCapture.new(capture_id: "capture_" + "0" * 26, kind: "idea",
      title: "Test", body: "Synthetic body", source: "test", captured_at: "2026-08-06T12:00:00Z")
    @events = []
  end

  def teardown
    return unless @home
    KnowledgeSDK.config_path = @previous
    FileUtils.remove_entry_secure(@home)
  end

  def lock_mode
    # Fresh file descriptions avoid relying on the thread-local nested-read shortcut.
    shared, exclusive = [File::LOCK_SH, File::LOCK_EX].map do |mode|
      File.open(@root) { |io| io.flock(mode | File::LOCK_NB) }
    end
    return :ex unless shared
    exclusive ? :free : :sh
  end

  def observe(fault = nil)
    observer = self
    events = @events
    constructor = Inventory.method(:new)
    decorated = lambda do |path|
      obj = constructor.call(path)
      real = obj.method(:signature)
      obj.define_singleton_method(:signature) do |bulk_only: false|
        mode = observer.lock_mode
        events << [mode, bulk_only]
        raise Errno::EACCES if mode == fault
        real.call(bulk_only: bulk_only)
      end
      obj
    end
    Inventory.stub(:new, decorated) { yield }
  end

  def receipts
    KnowledgeSDK::Runtime::Files.new(vault_root: @root).each_receipt.count
  end

  def test_cold_and_warm_observations
    @engine.on(:before_execute) { |_| @events << :entered }
    @engine.on(:before_commit) { |_| @events << :validated }
    observe do
      refute @engine.execute(@intent).replayed
      assert @engine.execute(@intent).replayed
    end
    assert_equal [[:sh, true], :entered, [:ex, false], :validated] * 2, @events
    assert_equal 1, receipts
    assert_equal :free, lock_mode
  end

  def test_preview_access_error_requires_two_checks_under_exclusive_lock
    observe(:sh) { refute @engine.execute(@intent).replayed }
    assert_equal [[:sh, true], [:ex, false], [:ex, false]], @events
    assert_equal 1, receipts
  end

  def test_exclusive_reread_access_error_never_accepts_preview
    observe(:ex) { assert_raises(KnowledgeGraph::ValidationError) { @engine.execute(@intent) } }
    assert_equal [[:sh, true], [:ex, false]], @events
    assert_empty Dir.glob(@root + "/Captures/**/*.md")
    assert_equal 0, receipts
    refute @engine.execute(@intent).replayed
    assert @engine.execute(@intent).replayed
  end

  def test_stale_preview_between_lock_phases
    %i[replace conflict revoke].each do |change|
      preview = @validator.method(:preview_notes)
      switch = lambda do
        token = preview.call
        assert_equal 32, token.last.bytesize
        assert_equal :free, lock_mode
        Gate.write(@root) do
          case change
          when :replace
            stat = File.stat(@source)
            File.write(@source, "edited")
            File.utime(stat.atime, stat.mtime, @source)
          when :conflict then File.write(@notes + "/new.icloud", "x")
          when :revoke then File.chmod(0, @source)
          end
        end
        token
      end
      @validator.stub(:preview_notes, switch) do
        assert_raises(KnowledgeGraph::TransactionError, KnowledgeGraph::ValidationError) { @engine.execute(@intent) }
      end
      assert_empty Dir.glob(@root + "/Captures/**/*.md")
      assert_equal 0, receipts
      File.chmod(0600, @source)
      FileUtils.rm_f(@notes + "/new.icloud")
    end
    refute @engine.execute(@intent).replayed
    assert @engine.execute(@intent).replayed
  end

  def test_preview_root_must_still_be_a_directory
    relocated = File.join(@home, "moved")
    %i[missing symlink].each do |change|
      preview = @validator.method(:preview_notes)
      switch = lambda do
        token = preview.call
        assert_equal 32, token.last.bytesize
        Gate.write(@root) do
          File.rename(@notes, relocated)
          File.symlink(relocated, @notes) if change == :symlink
        end
        token
      end
      @validator.stub(:preview_notes, switch) do
        assert_raises(KnowledgeGraph::TransactionError) { @engine.execute(@intent) }
      end
      assert_equal 0, receipts
      assert_empty Dir.glob(@root + "/Captures/**/*.md")
      File.unlink(@notes) if File.symlink?(@notes)
      File.rename(relocated, @notes)
    end
    refute @engine.execute(@intent).replayed
    assert @engine.execute(@intent).replayed
  end

  def test_pending_decision_suppresses_preview_and_recovers_before_replay
    skip unless Process.respond_to?(:fork)
    pid = fork do
      KnowledgeSDK::FileJournal::Record.prepend(Module.new do
        def decide
          super
          Process.kill("KILL", Process.pid)
        end
      end)
      @engine.execute(@intent)
      exit! 1
    end
    assert_equal Signal.list.fetch("KILL"), Process.wait2(pid).last.termsig
    marker = Gate.marker(Pathname.new(@root))
    assert marker.exist?
    assert_raises(Gate::Unavailable) { Gate.read(@root) { flunk } }
    observe do
      assert_nil @validator.preview_notes
      assert_empty @events
      assert @engine.execute(@intent).replayed
    end
    assert_equal [[:ex, false], [:ex, false]], @events
    refute marker.exist?
    assert_empty Dir.children(@private)
    assert_equal 1, receipts
    assert_equal 1, KnowledgeCapture::Store.new(vault_root: @root).all.size
    assert_equal "before", File.read(@source)
  end
end
