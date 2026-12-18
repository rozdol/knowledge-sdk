# frozen_string_literal: true

module KnowledgeSDK
  module Runtime
    class Conflict < Error; end

    class Migration
      # The trusted caller must read the isolated candidate with an actual
      # legacy SDK. Never discover an executable in the attached Vault.
      def rollback(writers_stopped: false, &verify_v18)
        raise Error, "stop all writers first" unless writers_stopped == true
        locked do
          state = @a.state
          if !state
            raise Error if @a.active
            next { "mode" => "files" }
          end
          case state.fetch("phase")
          when "active"
            raise Error, "legacy verification required" unless verify_v18
            state = prepare_return(state, verify_v18)
          when "returning"
            # Already verified. Only the exact pinned images may be resumed.
          else
            raise Error, "complete activation first"
          end
          finish_return(state)
        end
      end

      # A backup can tighten permissions. Authenticate source and copy separately.
      def previous_digest
        history_hash(@a.previous)
      end

      private

      def conflict!(reason)
        raise Conflict, "runtime rollback conflict: #{reason}"
      end

      # Include unknown files, empty directories, modes and names. Reject
      # links and special files before copying or digesting anything.
      def tree_hash(path)
        stat = path.lstat
        conflict!("unsupported entry") unless stat.directory? || (stat.file? && stat.nlink == 1)
        if stat.directory?
          entries = path.children.sort.map { |child| [child.basename.to_s, tree_hash(child)] }
          payload = ["dir", stat.mode & 0o777, entries]
        else
          payload = ["file", stat.mode & 0o777, Digest::SHA256.file(path).hexdigest]
        end
        Digest::SHA256.hexdigest(JSON.generate(payload))
      end

      def history_hash(dir)
        # Missing inputs are represented by empty files/directories on activation.
        hashes = %w[receipts audit.jsonl].map do |name|
          path = dir.join(name)
          if path.exist? || path.symlink?
            tree_hash(path)
          elsif name == "receipts"
            Digest::SHA256.hexdigest(JSON.generate(["dir", 0o700, []]))
          else
            Digest::SHA256.hexdigest(JSON.generate(["file", 0o600, Digest::SHA256.hexdigest("")]))
          end
        end
        Digest::SHA256.hexdigest(hashes.join)
      end

      def check_previous!(dir, expected)
        conflict!("previous generation") unless dir.directory? && !dir.symlink? &&
          dir.children.map { |p| p.basename.to_s }.sort == %w[audit.jsonl receipts] && history_hash(dir) == expected
      end

      def sync_tree(path)
        path.children.each { |child| sync_tree(child) } if path.directory?
        File.open(path, &:fsync)
      end

      def prepare_return(state, verifier)
        sql = active
        counts = sql.verify
        conflict!("unverified original") unless state["previous"]
        previous = @a.previous
        check_previous!(previous, state.fetch("previous"))
        conflict!("legacy audit write") unless @a.dir.join("audit.jsonl").children.size == 1
        db_hash = Digest::SHA256.file(@a.db).hexdigest
        unchanged = state["initial"] == db_hash
        generation = state.fetch("generation")
        token = SecureRandom.hex(32)
        archive = @a.dir.join(".group-a-#{token}")
        Dir.mkdir(archive, 0o700)
        candidate = archive.join("candidate")
        FileUtils.cp_r(previous, candidate, preserve: true)
        unless unchanged
          # Never permit a changed SQL history to discard legacy records.
          prior = Files.new(vault_root: @root, history: previous)
          prior.each_receipt do |key, raw|
            conflict!("legacy receipt") unless sql.receipt(key) == raw
          end
          File.open(previous.join("audit.jsonl"), "rb") do |old|
            File.open(candidate.join("audit.jsonl"), "wb") do |new_log|
              sql.each_audit do |line|
                conflict!("legacy audit") unless old.eof? || old.gets == line
                new_log.write(line)
              end
              conflict!("short audit") unless old.eof?
            end
          end
          sql.each_receipt do |key, raw|
            raise Error unless Files::FINGERPRINT.match?(key)
            path = candidate.join("receipts", "#{key}.json")
            @a.publish(path, raw) unless path.exist?
          end
        end
        compare!(Files.new(vault_root: @root, history: candidate), sql)
        images = %w[receipts audit.jsonl].to_h { |name| [name, tree_hash(candidate.join(name))] }
        Dir.mktmpdir("kg-v18-", @a.home.to_s) do |tmp|
          copy = Pathname.new(tmp).join(RUNTIME_PATH)
          FileUtils.mkdir_p(copy.dirname, mode: 0o700)
          FileUtils.cp_r(candidate, copy, preserve: true)
          conflict!("v18 verification") unless verifier.call(Pathname.new(tmp)) == true &&
            history_hash(copy) == history_hash(candidate)
        end
        check_previous!(previous, state.fetch("previous"))
        conflict!("source changed") unless @a.active == generation && Digest::SHA256.file(@a.db).hexdigest == db_hash
        sync_tree(archive)
        File.open(@a.dir, &:fsync)
        plan = state.merge("phase" => "returning", "archive" => token, "images" => images,
          "snapshot" => db_hash, "counts" => counts, "route" => unchanged ? "original" : "export")
        @a.publish(@a.pointer, JSON.generate(plan))
        plan
      end

      def relocate(from, to)
        conflict!("unsafe rename") if from.symlink? || to.exist? || to.symlink?
        File.rename(from, to)
        [from.dirname, to.dirname].uniq.each { |dir| File.open(dir, &:fsync) }
      end

      def finish_return(plan)
        token = plan.fetch("archive")
        raise Error unless Files::FINGERPRINT.match?(token)
        archive = @a.dir.join(".group-a-#{token}")
        candidate = archive.join("candidate")
        conflict!("unsafe archive") unless [archive, candidate].all? { |dir| dir.directory? && dir.realpath == dir }
        generation = plan.fetch("generation")
        [@a.dir, archive].each do |base|
          %w[-journal -wal -shm].each do |suffix|
            sidecar = base.join("runtime.sqlite3" + suffix)
            conflict!("unexpected SQLite sidecar") if sidecar.exist? || sidecar.symlink?
          end
        end
        # Validate every remaining source and every completed destination on
        # each restart, including the snapshot kept for subsequent recovery.
        %w[runtime.sqlite3 group-a.previous group-a.active].each do |name|
          src, saved = @a.dir.join(name), archive.join(name)
          conflict!("duplicate or missing artifact") if src.exist? == saved.exist? || src.symlink? || saved.symlink?
          path = src.exist? ? src : saved
          case name
          when "runtime.sqlite3"
            conflict!("database changed") unless @a.safe_file?(path) && Digest::SHA256.file(path).hexdigest == plan.fetch("snapshot")
          when "group-a.previous"
            check_previous!(path, plan.fetch("previous"))
          else
            conflict!("marker changed") unless @a.token?(path, generation)
          end
        end
        %w[receipts audit.jsonl].each do |name|
          staged, live, fence = candidate.join(name), @a.dir.join(name), archive.join(name)
          conflict!("unsafe destination") if [staged, live, fence].any?(&:symlink?)
          guard = fence.exist? ? fence : live
          if name == "audit.jsonl"
            conflict!("legacy audit write") unless guard.directory? && guard.children.size == 1
            guard = guard.join("sealed")
          end
          conflict!("fence changed") unless @a.token?(guard, generation)
          conflict!("duplicate files") if fence.exist? && staged.exist? && live.exist?
          image = staged.exist? ? staged : live
          conflict!("candidate changed") unless image.exist? && tree_hash(image) == plan.fetch("images").fetch(name)
        end
        %w[receipts audit.jsonl].each do |name|
          staged, live, fence = candidate.join(name), @a.dir.join(name), archive.join(name)
          relocate(live, fence) unless fence.exist?
          relocate(staged, live) if staged.exist?
        end
        %w[runtime.sqlite3 group-a.previous group-a.active].each do |name|
          relocate(@a.dir.join(name), archive.join(name)) unless archive.join(name).exist?
        end
        relocate(@stage, @a.home.join("retired-#{token}.sqlite3")) if @stage.exist?
        # The pointer remains 'returning' until both adapters can read
        # equivalent byte streams. Never expose a mixed generation.
        source = Persistent.new(@a, generation, path: archive.join("runtime.sqlite3"))
        compare!(Files.new(vault_root: @root, history: @a.dir), source)
        relocate(@a.pointer, @a.home.join("retired-#{token}.json"))
        plan.fetch("counts").merge("mode" => "files", "route" => plan.fetch("route"))
      end
    end
  end
end
