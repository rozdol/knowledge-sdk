# frozen_string_literal: true

require "digest"
require "tempfile"

# A successful YAML mapping with no type is ignored by the canonical pass.
# Reuse only that fact. Never memoize validation decisions, typed documents,
# references, paths, or text. The child re-reads every file in every candidate.
module KnowledgeCRMParseCache
  LIMIT = 131_072
  WIDTH = 32
  MAX = LIMIT * WIDTH
  FD = 3

  # Distinguish replies from requests. A torn, empty or stale exchange
  # must never be treated as a collection of successful parse results.
  def self.read_frame(file, kind)
    digest = file.read(WIDTH)
    bytes = file.read(MAX + 1) || "".b
    return unless bytes.bytesize <= MAX && (bytes.bytesize % WIDTH).zero?
    bytes if digest == Digest::SHA256.digest(kind + bytes)
  end

  def self.write_frame(file, kind, bytes)
    file.write(Digest::SHA256.digest(kind + bytes))
    file.write(bytes)
    file.flush
  end

  # Owned by one ExternalValidator. The unlink precedes even the random seed.
  # The worker has no environment variable, pathname or Vault entry to trust.
  class Channel
    def initialize
      @seed = Random.urandom(WIDTH).freeze
      @state = nil
    end

    def prepare(root)
      stat = File.stat(root)
      actor = ENV["KG_ACTOR_ID"]
      identity = [Process.pid, Process.euid, stat.dev, stat.ino, actor && Digest::SHA256.digest(@seed + actor.b)].freeze
      state = @state
      previous = state && state.first == identity ? state.last : "".b
      file = Tempfile.new("kg-crm-")
      file.unlink
      raise IOError unless file.stat.nlink.zero?
      file.binmode
      file.write(@seed)
      KnowledgeCRMParseCache.write_frame(file, "input", previous)
      file.rewind
      [identity, file]
    rescue IOError, SystemCallError, NotImplementedError
      file.close! if file
      nil
    end

    def publish(identity, file)
      file.rewind
      bytes = KnowledgeCRMParseCache.read_frame(file, "output")
      @state = bytes && [identity, bytes.freeze].freeze
    rescue IOError, SystemCallError
      @state = nil
    end
  end

  class Worker
    def initialize(io)
      @io = io.binmode
      seed = io.read(WIDTH)
      raise IOError unless seed && seed.bytesize == WIDTH
      parser = [RUBY_DESCRIPTION, Psych::VERSION, Psych.libyaml_version, ENV["TZ"], Encoding.default_external.name]
      @prefix = seed + Digest::SHA256.digest(parser.join("\0").b)
      raw = KnowledgeCRMParseCache.read_frame(io, "input")
      raise IOError unless raw
      @known = {}
      (0...raw.bytesize).step(WIDTH) { |i| @known[raw.byteslice(i, WIDTH)] = true }
      @current = {}
    end

    def parse(yaml)
      key = Digest::SHA256.digest(@prefix + yaml.b)
      if @known[key] || @current[key]
        @current[key] = true if @current.size < LIMIT
        return nil
      end
      mapping = yield
      @current[key] = true if @current.size < LIMIT && mapping && !mapping.key?("type")
      mapping
    end

    def publish
      @io.rewind
      @io.truncate(0)
      KnowledgeCRMParseCache.write_frame(@io, "output", @current.keys.join)
    end
  end
end
