# frozen_string_literal: true

require "tempfile"
require "digest"

# Private, transaction-local part of the candidate. Neither pathnames nor
# contents go into argv or the environment. No file is shared with the Vault.
module KnowledgeCRMParseCache
  class NotePack
    FD = 4
    MAX_BYTES = 8 * 1024 * 1024
    MAX_COUNT = 8192
    MAX_FILE = 65_536

    def self.eligible?(path)
      path.start_with?("Notes/") && path.end_with?(".md") && path.bytesize <= 1024 &&
        path.ascii_only? && path.match?(%r{\ANotes/(?:[A-Za-z0-9_-]+/)*[A-Za-z0-9_-]+\.md\z})
    end

    def initialize
      @size = @count = 0
      @digest = Digest::SHA256.new
      @file = Tempfile.new("kg-rc6-")
      @file.unlink
      @file.binmode
      raise IOError unless @file.stat.nlink.zero?
    rescue IOError, SystemCallError
      close
    end

    def add(path, input, length)
      return false unless @file && length <= MAX_FILE && @count < MAX_COUNT && self.class.eligible?(path)
      size = 8 + path.bytesize + length
      return false if @size + size > MAX_BYTES

      body = input.read(length + 1) || "".b
      raise IOError unless body.bytesize == length
      frame = [path.bytesize, length].pack("NN") << path.b << body.b
      raise IOError unless @file.write(frame) == size
      @digest.update(frame)
      @size += size
      @count += 1
      true
    end

    def attach(options)
      return [] if @count.zero?
      raise IOError unless @file.write(@digest.digest) == 32
      @file.rewind
      options[FD] = @file.to_io
      ["--notes"]
    end

    def close
      @file.close! if @file
      @file = nil
    end

    def self.unpack(io)
      stat = io.stat
      raise IOError unless stat.file? && stat.nlink.zero? && stat.uid == Process.euid && (stat.mode & 0077).zero?
      raise IOError unless stat.size.between?(41, MAX_BYTES + 32)
      bytes = io.binmode.read(stat.size - 32)
      raise IOError unless bytes && Digest::SHA256.digest(bytes) == io.read(32) && io.eof?
      result = {}
      pos = 0
      while pos < bytes.bytesize
        raise IOError unless pos + 8 <= bytes.bytesize && result.length < MAX_COUNT
        n, length = bytes.byteslice(pos, 8).unpack("NN")
        pos += 8
        raise IOError unless length <= MAX_FILE && n <= 1024 && pos + n + length <= bytes.bytesize
        path = bytes.byteslice(pos, n).force_encoding(Encoding::UTF_8)
        raise IOError unless eligible?(path) && !result.key?(path)
        result[path] = bytes.byteslice(pos + n, length).force_encoding(Encoding::UTF_8)
        pos += n + length
      end
      result
    end
  end
end
