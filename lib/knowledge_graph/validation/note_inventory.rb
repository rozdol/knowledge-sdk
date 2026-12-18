# frozen_string_literal: true

require "digest"

module KnowledgeGraph
  class ExternalValidator
    # The generic validator depends on Notes names, not Markdown bodies. This
    # shortcut applies only to a flat directory of ordinary readable .md files.
    # Fall back to the existing complete candidate on any ambiguous entry.
    class NoteInventory
      def self.signature(path)
        new(path).signature
      end

      def initialize(path)
        @path = path
      end

      def signature(bulk_only: false)
        flags = File::RDONLY
        flags |= File::NONBLOCK if defined?(File::NONBLOCK)
        flags |= File::NOFOLLOW if defined?(File::NOFOLLOW)
        File.open(@path, flags) do |directory|
          before = directory.stat
          raise TransactionError unless before.directory?
          token = bulk(directory)
          token ||= portable unless bulk_only
          after = File.lstat(@path)
          raise TransactionError unless after.directory? && stamp(before) == stamp(after)
          [stamp(before), token] if token
        end
      end

      private

      def stamp(stat)
        [stat.dev, stat.ino, stat.mode, stat.size, stat.mtime, stat.ctime]
      end

      def ordinary?(name)
        name.valid_encoding? && name.end_with?(".md") && !name.downcase.include?("conflicted copy")
      end

      def portable
        rows = {}
        Dir.each_child(@path) do |name|
          return unless ordinary?(name)
          path = File.join(@path, name)
          stat = File.lstat(path)
          return unless stat.file? && File.readable?(path)
          rows[name] = stamp(stat)
        end
        rows
      end

      # Darwin sys/attr.h, LP64. Only accept the exact packed attribute set
      # we requested. Include the name and every returned field except padding.
      # Order changes are conservative conflicts. No names survive this scan.
      COMMON = 0x80000000 | 1 | 2 | 8 | 0x400 | 0x800 | 0x20000 | 0x200000 | 0x2000000
      DATA_LENGTH = 0x200
      BUFFER_SIZE = 128 * 1024
      LAYOUT = "LLx8Lx4lLx4Lx36L"
      UNPACK_OFFSET = RUBY_VERSION >= "3.1"

      def bulk(directory)
        return unless RUBY_PLATFORM.include?("darwin")
        require "fiddle"
        return unless Fiddle::SIZEOF_LONG == 8
        pointer = Fiddle::TYPE_VOIDP
        int = Fiddle::TYPE_INT
        begin
          address = Fiddle::Handle::DEFAULT["getattrlistbulk"]
        rescue Fiddle::DLError
          return
        end
        fn = Fiddle::Function.new(address,
          [int, pointer, pointer, Fiddle::TYPE_SIZE_T, Fiddle::TYPE_LONG_LONG], int)
        attrs = [5, 0, COMMON, 0, 0, DATA_LENGTH, 0].pack("S2L5")
        buffer = "\0".b * BUFFER_SIZE
        digest = Digest::SHA256.new
        loop do
          count = fn.call(directory.fileno, attrs, buffer, BUFFER_SIZE, 8)
          return if count.negative?
          break if count.zero?

          pos = 0
          count.times do
            fields = UNPACK_OFFSET ? buffer.unpack(LAYOUT, offset: pos) : buffer.unpack("@#{pos}#{LAYOUT}")
            length, common, file, offset, size, kind, access = fields
            return unless common == COMMON && file == DATA_LENGTH && kind == 1 && (access & 4) == 4
            return unless offset == 72 && size > 1 && length >= 96 + size && pos + length <= BUFFER_SIZE
            name = buffer.byteslice(pos + 96, size - 1).force_encoding(Encoding::UTF_8)
            return unless ordinary?(name)
            digest.update(buffer.byteslice(pos, 96 + size))
            pos += length
          end
        end
        digest.digest
      rescue LoadError, NotImplementedError, NameError
        nil
      end
    end
  end
end
