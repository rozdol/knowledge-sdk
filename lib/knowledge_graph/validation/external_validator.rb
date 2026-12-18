# frozen_string_literal: true

require "open3"
require "pathname"
require "rbconfig"
require "tmpdir"
require_relative "candidate"

module KnowledgeGraph
  class ExternalValidator
    def initialize(vault_root:, validator_path:, copy_strategy: ENV.fetch("KG_VALIDATION_COPY", "copy"))
      @strategy = copy_strategy == "auto" ? "auto" : "copy"
      @vault_root = Pathname.new(vault_root)
      @validator_path = Pathname.new(validator_path)
      @crm = nil
      if @validator_path == KnowledgeSDK.root.join("validators/personal_crm/validate_vault.rb")
        require_relative "../../../validators/personal_crm/parse_cache"
        require_relative "../../../validators/personal_crm/note_pack"
        @crm = KnowledgeCRMParseCache::Channel.new
      end
    end

    # Overlap the first metadata scan with outstanding readers. This is
    # never a verdict. A fresh scan after validation under P0 is mandatory.
    def preview_notes
      return unless RUBY_PLATFORM.include?("darwin") &&
        @validator_path == KnowledgeSDK.root.join("validators/generic/validate_vault.rb")
      KnowledgeSDK::StorageGate.read(@vault_root) do
        path = @vault_root.join("Notes")
        stat = path.lstat
        next unless stat.directory? && stat.size >= 4096

        signature = NoteInventory.new(path.to_s).signature(bulk_only: true)
        signature if signature && signature.last.is_a?(String)
      end
    rescue KnowledgeSDK::StorageGate::Unavailable, TransactionError, SystemCallError, IOError
      nil
    end

    def call(context, preview: nil)
      Dir.mktmpdir("knowledge-graph-candidate-") do |candidate|
        generic = @validator_path == KnowledgeSDK.root.join("validators/generic/validate_vault.rb")
        identity, file = @crm.prepare(@vault_root) if @crm
        pack = KnowledgeCRMParseCache::NotePack.new if file
        surface = Candidate.new(@vault_root, candidate, @strategy, generic: generic, pack: pack, preview: preview)
        surface.prepare(context.transaction)
        stdout, stderr, status = validate_candidate(candidate, surface, identity, file, pack)
        return true if status.success?

        message = [stderr, stdout].reject(&:empty?).join("\n").strip
        raise ValidationError, message
      ensure
        pack.close if pack
        file.close! if file
      end
    rescue SystemCallError, IOError
      raise ValidationError, "validation candidate unavailable", cause: nil
    end

    private

    def validate_candidate(candidate, surface, identity, file, pack)
      args = if file
               options = { KnowledgeCRMParseCache::FD => file.to_io }
               switches = pack.attach(options)
               [@validator_path.dirname.join("incremental.rb").to_s, *switches, options]
             else
               [@validator_path.to_s]
             end
      result = Open3.capture3({ "VAULT_ROOT" => candidate }, RbConfig.ruby, *startup_flags, *args)
      surface.verify!
      @crm.publish(identity, file) if file && result.last.success?
      result
    end

    # The system Ruby ships all dependencies of both built-in scripts. Avoid
    # discovery of unrelated gems only when the default libraries are unambiguous.
    def startup_flags
      return [] unless RUBY_VERSION == "2.6.10" && RUBY_PLATFORM.include?("darwin")
      return [] unless RbConfig.ruby.start_with?("/System/Library/Frameworks/Ruby.framework/")
      return [] unless defined?(Gem::Specification) && !defined?(Bundler)
      return [] unless %w[RUBYOPT RUBYLIB BUNDLE_GEMFILE].all? { |key| ENV[key].to_s.empty? }
      trusted = %w[generic personal_crm].any? do |name|
        @validator_path == KnowledgeSDK.root.join("validators", name, "validate_vault.rb")
      end
      return [] unless trusted
      return [] if %w[psych date yaml uri pathname time stringio strscan digest].any? do |name|
        Gem::Specification.find_all_by_name(name).any? { |spec| !spec.default_gem? }
      end

      ["--disable-gems"]
    end
  end
end
