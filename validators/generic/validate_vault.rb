#!/usr/bin/env ruby
# frozen_string_literal: true

require "pathname"
require_relative "../capture_validator"

root = Pathname.new(ENV.fetch("VAULT_ROOT", ARGV.first || Dir.pwd)).expand_path
abort "Vault directory does not exist: #{root}" unless root.directory?

conflicts = Dir.glob("**/*", File::FNM_DOTMATCH, base: root.to_s).select do |path|
  basename = File.basename(path).downcase
  basename.include?("conflicted copy") || path.end_with?(".icloud")
end
abort "Vault contains sync-conflict or placeholder files" unless conflicts.empty?

capture_errors = KnowledgeCaptureValidator.validate(root)
abort capture_errors.join("\n") unless capture_errors.empty?

puts "OK: generic Obsidian Vault at #{root}"
