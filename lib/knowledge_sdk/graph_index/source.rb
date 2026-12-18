# frozen_string_literal: true

require "find"

module KnowledgeSDK
  class GraphIndex
    # Hash file bytes, not timestamps. Parse only the exact bytes inventoried.
    class Source
      PARSER = 1
      attr_reader :files, :settings, :digest

      def initialize(root)
        @root = root
        @files = {}
        schema = {}
        access = []
        walk(root) do |filename, relative, system, stat|
          access << [relative, stat.mode, stat.uid, stat.gid]
          destination = system ? schema : @files
          hash = file_hash(filename, stat)
          destination[relative] = [stat.size, hash]
        end
        @settings = {
          "parser" => PARSER, "sdk" => VERSION, "profile" => KnowledgeSDK.profile_for(root),
          "schema" => GraphIndex.hash_json(schema.sort),
          "plugins" => PluginRegistry.new.all.map { |plugin| plugin.values_at("name", "version") }
        }
        # Both inventories have unique relative paths. Compare only the
        # leading path, preserving the canonical v1 JSON byte order.
        @digest = GraphIndex.hash_json([@settings, @files.sort_by(&:first), access.sort_by(&:first)])
      end

      def walk(root)
        # Find always yields descendants of this absolute root. Avoid constructing
        # and normalizing two Pathnames and several stats per inventory entry.
        prefix = File.join(root.to_s, "")
        Find.find(root.to_s, ignore_error: false) do |filename|
          next if filename == root.to_s
          Find.prune if File.basename(filename).start_with?(".")
          stat = File.lstat(filename)
          raise Error, "unsafe_index_source" if stat.symlink?
          next if stat.directory?
          relative = filename.delete_prefix(prefix)
          system = relative.start_with?("_System/Schema/", "_System/Relationship Types/")
          next unless system || relative.end_with?(".md")
          next if relative.start_with?("_System/Templates/")
          raise Error, "unsafe_index_source" unless stat.file?
          yield filename, relative, system, stat
        end
      end

      def file_hash(filename, stat)
        return Digest::SHA256.file(filename).hexdigest if stat.size > 65_536
        bytes = File.binread(filename, stat.size + 1) || ""
        raise Error, "stale" unless bytes.bytesize == stat.size
        Digest::SHA256.hexdigest(bytes)
      end

      def each_document(selected = nil)
        registry = KnowledgeGraph::SchemaRegistry.new(vault_root: @root)
        registry.keys
        KnowledgeGraph::RelationshipRegistry.new(vault_root: @root).predicates
        @files.each do |relative, (size, sha)|
          next if selected && !selected.include?(relative)
          path = @root.join(relative)
          raise Error, "index_source_changed" unless path.realpath == path
          bytes = path.binread.force_encoding(Encoding::UTF_8)
          unless bytes.valid_encoding? && bytes.bytesize == size && Digest::SHA256.hexdigest(bytes) == sha
            raise Error, "index_source_changed"
          end
          capture_path = relative.start_with?("#{KnowledgeCapture::Store::ROOT}/")
          data, body = {}, bytes
          if capture_path || bytes.start_with?("---\n", "---\r\n")
            document = KnowledgeGraph::MarkdownDocument.parse(bytes, source: relative)
            data, body = document.frontmatter, document.body
          end
          record = nil
          if capture_path && data["type"] == "capture"
            record = KnowledgeCapture::Capture.new(data: data, body: body, relative_path: relative)
          elsif data["type"] && registry.key?(data["type"])
            id = data.fetch("id")
            raise Error, "invalid_index_record" unless id.is_a?(String) && !id.empty?
            record = KnowledgeIntelligence::RecordSnapshot.new(
              id: id, type: data["type"], name: data["name"], path: relative, data: data
            )
          end
          yield relative, size, sha, record, body, data
        end
      end
    end
  end
end
