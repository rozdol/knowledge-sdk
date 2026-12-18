# frozen_string_literal: true

require "fileutils"
require "set"
require_relative "note_inventory"

module KnowledgeGraph
  class ExternalValidator
    # A new private tree for one validation. No hard links, shell commands,
    # persisted parse data or dependency on the optional graph index.
    class Candidate
      def initialize(root, directory, strategy, generic: false, pack: nil, preview: nil)
        @preview = preview
        @pack = pack
        @generic = generic
        @root = File.realpath(root)
        @directory = File.realpath(directory)
        if @directory == @root || @directory.start_with?(File.join(@root, ""))
          raise ValidationError, "candidate must be outside the vault"
        end
        @clone = strategy == "auto" && clone_function
      end

      def prepare(transaction)
        @project = @generic && transaction.instance_of?(Transaction) &&
          transaction.changed_paths.all? { |p| p.start_with?("Captures/", ".knowledge/") }
        @baseline = inventory(@preview)
        if @project && @preview && !@notes.key?("Notes")
          raise TransactionError, "validation source changed"
        end
        @original_notes = @notes
        overlay = transaction.instance_of?(Transaction) ? transaction.changed_paths.to_set : []
        # No implicit aliases or file/parent collisions: project only
        # exact edits of existing Notes or operations in known sibling trees.
        if @pack
          safe = transaction.instance_of?(Transaction) && overlay.all? do |path|
            path.start_with?("Captures/", ".knowledge/") ||
              (@baseline.key?(path) && KnowledgeCRMParseCache::NotePack.eligible?(path))
          end
          @pack = nil unless safe
        end
        parents = {}
        directory = File.open(@directory) if @clone
        begin
          @baseline.each do |relative, expected|
            next if overlay.include?(relative)
            parent = File.dirname(relative)
            unless parents[parent]
              FileUtils.mkdir_p(File.join(@directory, parent), mode: 0700) unless parent == "."
              parents[parent] = true
            end
            copy(relative, expected, directory)
          end
        ensure
          directory.close if directory
        end
        transaction.materialize_to(@directory)
      end

      def verify!
        raise TransactionError, "validation source changed" unless @baseline == inventory && @original_notes == @notes
      end

      private

      def inventory(preview = nil)
        @notes = {}
        files = {}
        pending = [""]
        until pending.empty?
          prefix = pending.pop
          Dir.each_child(File.join(@root, prefix)) do |name|
            next if prefix.empty? && %w[.git .obsidian].include?(name)
            relative = prefix + name
            stat = File.lstat(File.join(@root, relative))
            if stat.directory?
              # Project each eligible leaf independently. Never hide a
              # conflicting ancestor by omitting its only materialized child.
              if @project && (relative == "Notes" || relative.start_with?("Notes/")) &&
                 relative.split("/").none? { |part| part.end_with?(".icloud") || part.downcase.include?("conflicted copy") }
                signature = relative == "Notes" && preview
                signature ||= NoteInventory.signature(File.join(@root, relative))
                if signature
                  @notes[relative] = signature
                  next
                end
              end
              pending << relative + "/"
            elsif name.end_with?(".md", ".icloud") || name.downcase.include?("conflicted copy")
              raise ValidationError, "unsafe validation source" unless stat.file?
              files[relative] = fingerprint(stat)
            end
          end
        end
        files
      end

      def fingerprint(stat)
        [stat.dev, stat.ino, stat.mode, stat.size, stat.mtime, stat.ctime]
      end

      def copy(relative, expected, directory)
        path = File.join(@root, relative)
        destination = File.join(@directory, relative)
        flags = File::RDONLY | File::BINARY
        flags |= File::NOFOLLOW if defined?(File::NOFOLLOW)
        flags |= File::NONBLOCK if defined?(File::NONBLOCK)
        File.open(path, flags) do |input|
          unless fingerprint(input.stat) == expected
            raise TransactionError, "validation source changed"
          end
          next if @pack && @pack.add(relative, input, expected[3])
          unless clone_file(input, directory, relative)
            File.open(destination, "wbx", 0600) { |out| copy_bytes(input, out, expected[3]) }
          end
          stat = File.lstat(destination)
          unless stat.file? && stat.nlink == 1 && stat.size == expected[3] &&
                 [stat.dev, stat.ino] != expected.first(2)
            raise ValidationError, "candidate isolation failed"
          end
        end
      end

      # A single bounded read avoids setting up a transfer for tiny notes.
      def copy_bytes(input, output, size)
        return IO.copy_stream(input, output) if size > 65_536

        data = input.read(size + 1) || ""
        raise TransactionError, "validation source changed" unless data.bytesize == size
        raise IOError unless output.write(data) == size
      end

      # Darwin clones a regular file from an already verified descriptor.
      # Never substitute link(2), even temporarily. Other hosts use byte copies.
      def clone_function
        return unless RUBY_PLATFORM.include?("darwin")
        require "fiddle"
        int = Fiddle::TYPE_INT
        Fiddle::Function.new(Fiddle::Handle::DEFAULT["fclonefileat"],
                             [int, int, Fiddle::TYPE_VOIDP, int], int)
      rescue LoadError, NotImplementedError, StandardError
        nil
      end

      def clone_file(input, directory, relative)
        return false unless @clone
        return true if @clone.call(input.fileno, directory.fileno, relative, 0).zero?
        # Disable further attempts for this candidate on unsupported volumes.
        # Exclusive destination creation prevents following an unexpected entry.
        @clone = nil
        false
      end
    end
  end
end
