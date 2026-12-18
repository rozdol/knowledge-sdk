# frozen_string_literal: true

# Internal entry point. The public validator never consumes descriptors.
require "yaml"
require_relative "parse_cache"

CRM_CACHE = begin
  io = File.for_fd(KnowledgeCRMParseCache::FD, "r+b")
  stat = io.stat
  raise IOError unless stat.file? && stat.nlink.zero? && stat.uid == Process.euid && (stat.mode & 0077).zero?
  KnowledgeCRMParseCache::Worker.new(io)
rescue IOError, SystemCallError, TypeError
  nil
end
if ARGV == ["--notes"]
  require_relative "note_pack"
  CRM_NOTES = KnowledgeCRMParseCache::NotePack.unpack(File.for_fd(KnowledgeCRMParseCache::NotePack::FD, "rb"))
elsif !ARGV.empty?
  abort "unknown validator arguments"
end
require_relative "validate_vault"
