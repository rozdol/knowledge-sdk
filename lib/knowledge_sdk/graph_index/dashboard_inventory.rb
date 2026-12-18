# frozen_string_literal: true

module KnowledgeSDK
  class GraphIndex
    # Request-local replacement for readdir + lstat. Only metadata is batched.
    # An unavailable native symbol or unsupported volume uses ordinary lstat.
    class DashboardInventory
      # Darwin sys/attr.h (LP64): returned attributes, name, device, type,
      # modification/change times, uid, gid, mode, file ID and data length.
      COMMON = 0x80000000 | 1 | 2 | 8 | 0x400 | 0x800 | 0x8000 | 0x10000 | 0x20000 | 0x2000000
      DATA_LENGTH = 0x200
      BUFFER_SIZE = 128 * 1024
      Entry = Struct.new(:kind, :size, :uid, :gid, :mode, :stamp, :coarse) do
        def file?
          kind == 1
        end

        def directory?
          kind == 2
        end

        def symlink?
          kind == 5
        end
      end

      def initialize
        @native = native_function
        return unless @native
        @attributes = [5, 0, COMMON, 0, 0, DATA_LENGTH, 0].pack("S2L5")
        @buffer = "\0".b * BUFFER_SIZE
      end

      def each(path, &block)
        return if @native && bulk(path, &block)
        Dir.each_child(path) { |name| yield name, nil }
      end

      private

      def native_function
        return unless RUBY_PLATFORM.include?("darwin") && Encoding.find("filesystem") == Encoding::UTF_8
        require "fiddle"
        return unless Fiddle::SIZEOF_LONG == 8
        ptr = Fiddle::TYPE_VOIDP
        int = Fiddle::TYPE_INT
        Fiddle::Function.new(Fiddle::Handle::DEFAULT["getattrlistbulk"],
          [int, ptr, ptr, Fiddle::TYPE_SIZE_T, Fiddle::TYPE_LONG_LONG], int)
      rescue LoadError, NotImplementedError, StandardError
        nil
      end

      def bulk(path)
        flags = File::RDONLY
        flags |= File::NOFOLLOW if defined?(File::NOFOLLOW)
        flags |= File::NONBLOCK if defined?(File::NONBLOCK)
        File.open(path, flags) do |directory|
          raise Error unless directory.stat.directory?
          started = false
          loop do
            count = @native.call(directory.fileno, @attributes, @buffer, BUFFER_SIZE, 8)
            return false if count.negative? && !started
            raise Error if count.negative?
            return true if count.zero?
            started = true
            pos = 0
            count.times do
              length, common, file, offset, size, kind = @buffer.unpack("@#{pos}LLx8Lx4lLx4L")
              raise Error unless length && length >= 40 && pos + length <= BUFFER_SIZE && offset && offset >= 16
              raise Error unless (common & 1) == 1 && size > 1 && 24 + offset + size <= length
              raise Error unless @buffer.getbyte(pos + 24 + offset + size - 1).zero?
              name = @buffer.byteslice(pos + 24 + offset, size - 1).force_encoding(Encoding::UTF_8)
              raise Error unless name.valid_encoding? && !name.include?("/") && !name.include?("\0")
              # Only trust the fixed layout of ordinary files. Directories,
              # special files and partial masks always get an independent lstat.
              entry = nil
              if kind == 1 && common == COMMON && file == DATA_LENGTH && offset == 76
                nanos, uid, gid, mode, bytes = @buffer.unpack("@#{pos + 64}qL3x8Q")
                # Include every field from st_dev to data length, with both
                # nanosecond timestamps. Do not retain the entire input buffer.
                entry = Entry.new(kind, bytes, uid, gid, mode, @buffer.byteslice(pos + 32, 68), nanos.zero?)
              end
              yield name, entry
              pos += length
            end
          end
        end
      end
    end
    private_constant :DashboardInventory
  end
end
