# frozen_string_literal: true

require "digest"
require "fileutils"
require "pathname"
require "tempfile"
require "tmpdir"

module KnowledgeGraph
  class Transaction
    Snapshot = Struct.new(:exists, :content, :mode, :fingerprint, keyword_init: true)

    attr_reader :state, :prepared_audit_id, :write_revision

    def initialize(vault_root:, after_apply: nil, journal: nil)
      @journal = journal
      @runtime_sql = nil
      @operations = nil
      @coordinated_insert = false
      @prepared_audit_id = nil
      @file_audit = nil
      @lock_owner = nil
      @vault_root = Pathname.new(vault_root).expand_path
      @after_apply = after_apply
      @write_revision = 0
      @writes = {}
      @deletes = {}
      @snapshots = {}
      @read_dependencies = {}
      @graph_repository = nil
      @state = :open
    end

    def write(relative_path, content)
      ensure_open!
      relative = normalize(relative_path)
      capture(relative)
      @write_revision += 1
      @deletes.delete(relative)
      @writes[relative] = content.to_s.dup.freeze
      self
    end

    def delete(relative_path)
      ensure_open!
      relative = normalize(relative_path)
      capture(relative)
      @write_revision += 1
      @writes.delete(relative)
      @deletes[relative] = true
      self
    end

    def move(source, destination)
      ensure_open!
      source = normalize(source)
      destination = normalize(destination)
      content = read(source)
      raise EntityNotFound, "cannot move missing path #{source}" if content.nil?

      write(destination, content)
      delete(source)
      self
    end

    def read(relative_path)
      ensure_open!
      relative = normalize(relative_path)
      return @writes.fetch(relative) if @writes.key?(relative)
      return nil if @deletes.key?(relative)

      path = absolute(relative)
      path.file? ? path.binread : nil
    end

    def exist?(relative_path)
      !read(relative_path).nil?
    end

    def changed_paths
      (@writes.keys + @deletes.keys).uniq.sort.freeze
    end

    def materialize_to(destination_root)
      ensure_open!
      root = Pathname.new(destination_root)
      @writes.each do |relative, content|
        next if sql_receipt?(relative)
        destination = root.join(relative)
        FileUtils.mkdir_p(destination.dirname)
        destination.delete if destination.file?
        destination.binwrite(content)
      end
      @deletes.each_key do |relative|
        destination = root.join(relative)
        destination.delete if destination.file?
      end
      destination_root
    end

    def graph_repository(registry)
      ensure_open!
      raise TransactionError, "foreign repository" unless registry.vault_root.realpath == @vault_root.realpath
      @graph_repository ||= guard_repository(Repository.new(vault_root: @vault_root, registry: registry))
    end

    def guard_repository(repository)
      ensure_open!
      @read_dependencies[repository] ||= repository.track_changes!
    end

    def operation_session?
      @journal && @journal.operations
    end

    def coordinate_operation(writer)
      raise TransactionError, "unsupported Dataset writer" unless operation_session? && writer.operation_ready?
      coordinate_insert(writer.insert_log)
      @operation_writer = writer
      @operations = KnowledgeSDK::DatasetOperations.new(writer.insert_log)
    end

    def operation?
      !@operations.nil?
    end

    def run_operation(context, &block)
      @operation_writer.with_registration_snapshot(self) do
        @operations.run(self, @intent_fingerprint, context.intent, context.method(:mark_external_commit), &block)
      end
    end

    def verify_operation_receipt!(intent, fingerprint, raw)
      KnowledgeSDK::DatasetOperations.new(@journal.insert_log).verify_receipt!(
        fingerprint, raw, required: intent.is_a?(KnowledgeSDK::DatasetCommand)
      )
    end

    def stage_operation_audit(audit)
      @operation_audit = audit
      @prepared_audit_id = audit.fetch("id")
    end

    def prepare_operation(proof)
      raise TransactionError, "existing operation target" if @snapshots.values.any?(&:exists)
      @read_dependencies.each_key(&:verify_unchanged!)
      @snapshots.each_key { |relative| verify_unchanged!(relative) }
      @journal.prepare_operation(journal_entries, @intent_fingerprint, proof, @operation_audit)
    end

    def coordinate_insert(log)
      unless log && @journal && @journal.insert_log.equal?(log)
        raise TransactionError, "matching signed Dataset writer and audit log required"
      end
      verify_audit_destination!
      @coordinated_insert = true
    end

    def coordinated_insert?
      @coordinated_insert
    end

    def prepare_insert(proof, audit)
      receipt = "#{KnowledgeSDK::RUNTIME_PATH}/receipts/#{@intent_fingerprint}.json"
      unless coordinated_insert? && changed_paths == [receipt] && !@snapshots.fetch(receipt).exists &&
             proof.fetch("result")[2] == audit.dig("intent", "params", "intent_id")
        raise TransactionError, "invalid staged Dataset receipt"
      end
      @read_dependencies.each_key(&:verify_unchanged!)
      verify_unchanged!(receipt)
      @journal.prepare_insert(journal_entries, @intent_fingerprint, proof, audit)
      @prepared_audit_id = audit.fetch("id")
    end

    def stage_file_audit(audit)
      verify_audit_destination!
      @file_audit = JSON.parse(JSON.generate(audit))
      @prepared_audit_id = @file_audit.fetch("id")
    end

    def bind_file_intent(fingerprint, deferred)
      return unless @journal
      raise TransactionError, "file journal cannot coordinate deferred operations" if deferred && !coordinated_insert?
      extra_reads = @read_dependencies.keys
      extra_reads.delete(@graph_repository) if coordinated_insert?
      if coordinated_insert? && (!changed_paths.empty? || !extra_reads.empty?)
        raise TransactionError, "additional staged changes with Dataset insert"
      end

      @intent_fingerprint = fingerprint
    end

    def journaled?
      !@journal.nil?
    end

    # Serialize receipt lookup and dispatch with recovery and commit. A
    # provisional receipt from another process must never count as a replay.
    def with_file_recovery(audit_log)
      @audit_log = audit_log
      ensure_open!
      raise TransactionError, "nested file journal execution" if Thread.current[:kg_file_execution]

      KnowledgeSDK::StorageGate.write(@vault_root) do
        @journal.check_marker!
        @runtime_sql = KnowledgeSDK::Runtime.persistent(@vault_root)
        @runtime_sql.connect(write: true) { true } if @runtime_sql
        locked_recovery { yield }
      end
    end

    def locked_recovery
      with_lock do
        begin
          Thread.current[:kg_file_execution] = true
          @lock_owner = Thread.current
          recover! if @journal.pending?
          yield
        ensure
          @lock_owner = nil
          Thread.current[:kg_file_execution] = nil
        end
      end
    end

    private :locked_recovery

    def commit
      ensure_open!
      with_lock do
        if coordinated_insert?
          raise TransactionError, "missing prepared receipt" unless @prepared_audit_id
          recover!(require_commit: true)
          @state = :committed
          next
        end
        raise TransactionError, "pending file recovery" if @journal && @journal.pending?
        applied = []
        journaled = @journal && !changed_paths.empty?
        begin
          @read_dependencies.each_key(&:verify_unchanged!)
          @snapshots.each_key { |relative| verify_unchanged!(relative) }
          @journal.prepare(journal_entries, @intent_fingerprint, @file_audit) if journaled
          apply_changes!(applied)
          if journaled
            changed_paths.each do |relative|
              next if sql_receipt?(relative)
              unless applied_image?(relative, snapshot(relative))
                raise TransactionError, "file changed before commit decision"
              end
            end
            sync_directories(changed_paths)
            @journal.decide
          end
          @state = :committed
        rescue StandardError => error
          rollback_after_failure(error, applied)
        ensure
          if journaled && [:rolled_back, :committed].include?(@state) && @journal.pending?
            sync_directories(applied) if @state == :rolled_back
            if @state == :committed && @file_audit
              if @runtime_sql
                commit_runtime(@journal.read, [@file_audit])
              else
                @audit_log.append_once(@file_audit)
              end
            end
            @journal.clear
          end
        end
      end
      self
    end

    def rollback
      return self if @state == :rolled_back
      ensure_open!

      @writes.clear
      @deletes.clear
      @state = :rolled_back
      self
    end

    private

    def sql_receipt?(relative)
      @runtime_sql && relative.match?(%r{\A\.knowledge/runtime/receipts/[a-f0-9]{64}\.json\z})
    end

    def commit_runtime(plan, events)
      receipts = {}
      plan.fetch("entries").each do |entry|
        relative = entry.fetch("path")
        next unless sql_receipt?(relative)
        key = File.basename(relative, ".json")
        image = decode_image(entry.fetch("after"))
        raise TransactionError, "invalid receipt" unless image.exists && !entry["before"] &&
          JSON.parse(image.content.dup).fetch("fingerprint") == key && events.any? { |event| event["fingerprint"] == key }
        receipts[key] = image.content
      end
      @runtime_sql.commit(events, receipts)
    end

    def verify_audit_destination!
      destination = absolute("#{KnowledgeSDK::RUNTIME_PATH}/audit.jsonl")
      unless @audit_log.instance_of?(AuditLog) &&
             @audit_log.path.dirname.parent.parent.realpath == @vault_root &&
             @audit_log.path.basename.to_s == "audit.jsonl" &&
             (@runtime_sql || !destination.exist? || destination.file?)
        raise TransactionError, "standard Vault audit required"
      end
    end

    def recover!(require_commit: false)
      plan = @journal.read
      general = plan.fetch("decision") == "operation"
      mixed = general || plan.fetch("decision") == "insert"
      if mixed
        verify_audit_destination!
        log = @journal.insert_log
        committed = if general
                      KnowledgeSDK::DatasetOperations.new(log).committed?(plan.fetch("proof"))
                    else
                      log.committed_insert?(plan.fetch("proof"))
                    end
        unless committed
          raise TransactionError, "missing insert decision" if require_commit
          plan.fetch("entries").each do |entry|
            next if sql_receipt?(entry.fetch("path"))
            path = absolute(normalize(entry.fetch("path")))
            raise TransactionError, "receipt without insert decision" if path.exist?
          end
          @journal.clear
          return
        end
      else
        raise TransactionError, "unexpected file decision" if require_commit
        committed = plan.fetch("decision") == "committed"
      end
      repairs = plan.fetch("entries").map do |entry|
        relative = normalize(entry.fetch("path"))
        next if sql_receipt?(relative)
        before, after = %w[before after].map { |key| decode_image(entry.fetch(key)) }
        expected, target = committed ? [before, after] : [after, before]
        current = snapshot(relative)
        next if matches_image?(current, target)
        raise TransactionError, "file recovery conflict" unless matches_image?(current, expected)

        [relative, expected, target]
      end
      repairs.compact.each do |relative, expected, target|
        raise TransactionError, "file recovery conflict" unless matches_image?(snapshot(relative), expected)
        path = absolute(relative)
        target.exists ? atomic_write(path, target.content, target.mode) : path.delete
      end
      sync_directories(plan.fetch("entries").map { |entry| entry.fetch("path") })
      registration = plan.dig("proof", "registration") if general
      if committed && (mixed || plan["format"] == 5)
        verify_audit_destination!
        if @runtime_sql
          commit_runtime(plan, [registration, plan.fetch("audit")].compact)
        else
          @audit_log.append_once(registration) if registration
          @audit_log.append_once(plan.fetch("audit"))
        end
      end
      @journal.outbox.enqueue(plan.fetch("delivery")) if plan["delivery"]
      @journal.clear
    end

    def journal_entries
      changed_paths.map do |relative|
        old = @snapshots.fetch(relative)
        { "path" => relative, "before" => image(old.content, old.mode),
          "after" => image(@writes[relative], old.mode || 0o644) }
      end
    end

    def image(content, mode)
      return nil unless content
      { "bytes" => Base64.strict_encode64(content), "mode" => mode, "sha256" => fingerprint(content) }
    end

    def decode_image(data)
      return Snapshot.new(exists: false, fingerprint: :missing) unless data
      bytes = Base64.strict_decode64(data.fetch("bytes"))
      raise TransactionError, "invalid journal image" unless fingerprint(bytes) == data.fetch("sha256")
      Snapshot.new(exists: true, content: bytes, mode: data.fetch("mode"), fingerprint: fingerprint(bytes))
    end

    def matches_image?(current, image)
      current.fingerprint == image.fingerprint && current.mode == image.mode
    end

    def applied_image?(relative, current)
      return false unless current.fingerprint == fingerprint(@writes[relative])
      return true unless @journal && current.exists

      current.mode == (@snapshots.fetch(relative).mode || 0o644)
    end

    def sync_directories(paths)
      directories = {}
      paths.each do |relative|
        absolute(relative).dirname.ascend do |dir|
          directories[dir] = true if dir.directory?
          break if dir == @vault_root
        end
      end
      directories.keys.sort_by { |dir| -dir.to_s.size }.each { |dir| File.open(dir, &:fsync) }
    end

    def normalize(relative_path)
      raw = relative_path.to_s
      candidate = Pathname.new(raw)
      clean = candidate.cleanpath.to_s
      invalid = raw.empty? || raw.include?("\0") || candidate.absolute? || clean == "." ||
                clean == ".." || clean.start_with?("../")
      raise TransactionError, "path must stay inside the vault: #{raw.inspect}" if invalid

      clean
    end

    def absolute(relative)
      path = @vault_root.join(relative)
      current = path
      until current == @vault_root
        raise TransactionError, "symlink paths are not writable: #{relative}" if current.symlink?
        current = current.parent
      end
      path
    end

    def capture(relative)
      @snapshots[relative] ||= snapshot(relative)
    end

    def snapshot(relative)
      path = absolute(relative)
      if @journal && path.exist? && !path.file?
        raise TransactionError, "non-regular journal target"
      end
      return Snapshot.new(exists: false, fingerprint: fingerprint(nil)).freeze unless path.file?

      content = path.binread
      Snapshot.new(
        exists: true,
        content: content.freeze,
        mode: path.stat.mode & 0o777,
        fingerprint: fingerprint(content)
      ).freeze
    end

    def fingerprint(content)
      content.nil? ? :missing : Digest::SHA256.hexdigest(content)
    end

    def verify_unchanged!(relative)
      current = snapshot(relative)
      original = @snapshots.fetch(relative)
      return if current.fingerprint == original.fingerprint && (!@journal || current.mode == original.mode)

      raise TransactionError, "concurrent modification detected for #{relative}"
    end

    def with_lock
      return yield if @lock_owner == Thread.current
      digest = Digest::SHA256.hexdigest(@vault_root.to_s)
      lock_path = File.join(Dir.tmpdir, "knowledge-graph-#{digest}.lock")
      File.open(lock_path, File::RDWR | File::CREAT, 0o600) do |lock|
        lock.flock(File::LOCK_EX)
        yield
      ensure
        lock.flock(File::LOCK_UN) rescue nil
      end
    end

    def apply_changes!(applied)
      (@writes.keys.sort + @deletes.keys.sort).each do |relative|
        next if sql_receipt?(relative)
        verify_unchanged!(relative)
        path = absolute(relative)
        if @writes.key?(relative)
          atomic_write(path, @writes.fetch(relative), @snapshots.fetch(relative).mode)
        elsif path.file?
          path.delete
        else
          next
        end
        applied << relative
        @after_apply&.call(relative, applied.size)
      end
    end

    def atomic_write(path, content, mode = nil)
      FileUtils.mkdir_p(path.dirname)
      Tempfile.create([".#{path.basename}", ".kg-tmp"], path.dirname.to_s) do |temporary|
        temporary.binmode
        temporary.write(content)
        temporary.flush
        temporary.chmod(mode || 0o644)
        temporary.fsync
        temporary.close
        File.rename(temporary.path, path.to_s)
      end
    end

    def rollback_after_failure(error, applied)
      conflicts = []
      applied.reverse_each do |relative|
        begin
          current = snapshot(relative)
          original = @snapshots.fetch(relative)
          next if current.fingerprint == original.fingerprint
          if !applied_image?(relative, current)
            conflicts << relative
          elsif original.exists
            atomic_write(absolute(relative), original.content, original.mode)
          else
            absolute(relative).delete
          end
        rescue StandardError
          conflicts << relative
        end
      end
      unless conflicts.empty?
        @state = :rollback_failed
        raise TransactionError, "transaction failed (#{error.message}); rollback conflict on #{conflicts.size} paths"
      end
      @state = :rolled_back
      raise TransactionError, error.message, error.backtrace
    end

    def ensure_open!
      raise TransactionError, "transaction is #{@state}" unless @state == :open
    end
  end
end
