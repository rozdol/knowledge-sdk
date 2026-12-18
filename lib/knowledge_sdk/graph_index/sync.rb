# frozen_string_literal: true

module KnowledgeSDK
  class GraphIndex
    # The audit end offset orders hints within one append-only history. It is
    # never trusted as proof of completeness, even on a replay or recovery.
    def self.after_commit(root, paths)
      return unless IndexReads.settings(root)["sync"] == "after_commit"
      new(vault_root: root).sync(changed_paths: paths)
    rescue StandardError, LoadError
      # A competing publisher, pending recovery or disk error leaves the
      # canonical commit intact. The next sync starts with a full inventory.
      nil
    end

    def sync(changed_paths: [])
      offset = Runtime.reader(@root).audit_size
      update(:sync, hints: changed_paths, sequence: offset)
    rescue SystemCallError, Runtime::Error
      raise Error, "index_invalid", cause: nil
    end

    private

    def reconcile(secret, base, hints, sequence)
      source = Source.new(@root)
      return generate(secret, source: source, sequence: sequence) unless base

      selected = validate(base) do |db|
        metadata = db.execute("SELECT key,value FROM index_metadata").to_h
        # Older v1 files have no reverse mapping for unresolved links.
        next unless metadata["dependencies"] == "1"
        next unless source.settings.all? { |key, value| metadata[key] == JSON.generate(value) }
        if base["source"] == source.digest
          check_source(base)
          return base
        end
        affected(db, source, secret, hints)
      end
      generate(secret, source: source, base: selected && base, selected: selected, sequence: sequence)
    end

    def affected(db, source, secret, hints)
      old = {}
      db.execute("SELECT path,bytes,sha256 FROM documents") { |path, size, hash| old[path] = [size, hash] }
      changed = Set.new
      # Consume committed paths first, then reconcile every path independently.
      [hints, old.keys, source.files.keys].each do |paths|
        paths.each { |path| changed << path if old[path] != source.files[path] }
      end
      selected = changed.dup
      changed.each do |path|
        tag = GraphIndex.tag(secret, "target", path.sub(/\.md\z/, ""))
        db.execute("SELECT source_path FROM link_dependencies WHERE target_hash=?", [tag]) do |row|
          selected << row.first
        end
      end
      selected
    end
  end
end
