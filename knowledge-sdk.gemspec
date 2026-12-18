# frozen_string_literal: true

require_relative "lib/knowledge_sdk/version"

Gem::Specification.new do |spec|
  spec.name = "knowledge-sdk"
  spec.version = KnowledgeSDK::VERSION
  spec.summary = "Vault-independent Knowledge SDK for Obsidian Markdown knowledge graphs"
  spec.description = "CLI, Engine, Gateway, plugins, orchestration, capture inbox, extraction, planning, Dataset Engine, and deterministic cross-knowledge analysis for attached Obsidian Vaults."
  spec.authors = ["Knowledge SDK contributors"]
  spec.license = "MIT"
  spec.required_ruby_version = Gem::Requirement.new(">= 2.6")
  spec.files = Dir[
    "VERSION", "LICENSE", "README.md", "INSTALL.md", "AI_PROJECT_CONTEXT.md",
    "ARCHITECTURE_DECISIONS.md", "AGENTS.md", "bin/*", "lib/**/*.rb", "config/**/*", "docs/**/*",
    "plugins/**/*", "validators/**/*", "schemas/**/*", "templates/**/*",
    "adapters/**/*", "migrations/**/*", "acceptance/**/*"
  ].select { |path| File.file?(path) }
  spec.bindir = "bin"
  spec.executables = ["kg", "kg-migrate-local"]
  spec.require_paths = ["lib"]
  spec.add_runtime_dependency "sqlite3", ">= 1.3", "< 3.0"
  # Bundled libraries are separate gems on modern Ruby; keep minimum-Ruby
  # default versions admissible while making Bundler/installed use explicit.
  spec.add_runtime_dependency "base64", ">= 0.1", "< 1.0"
  spec.add_runtime_dependency "csv", ">= 3.0", "< 4.0"
  spec.add_runtime_dependency "bigdecimal", ">= 1.4", "< 5.0"
  spec.add_runtime_dependency "rexml", ">= 3.1", "< 4.0"
  spec.add_development_dependency "minitest", ">= 5.11", "< 5.27"
  spec.add_development_dependency "rake", ">= 12.3", "< 14.0"
end
