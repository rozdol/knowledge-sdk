# frozen_string_literal: true

module KnowledgeSDK
  module Runtime
    # Per-Inventory byte counter. The operator schedule is external to the Vault.
    class InventoryFiles
      def initialize(vault_root:)
        @vault = File.realpath(vault_root)
        @root = File.join(@vault, RUNTIME_PATH, "orchestration")
        @bytes = 0
      end

      def schedule(path)
        read(path, configuration: true, maximum: 65_536)
      end

      def jobs
        folder = File.join(@root, "jobs")
        check_runtime(folder)
        raise KnowledgeOrchestration::InventoryUnavailable, "job_history_unavailable" unless File.directory?(folder)
        names = []
        Dir.each_child(folder) do |name|
          next unless File.fnmatch?("workflow-job_*.json", name)
          names << name
          raise KnowledgeOrchestration::InventoryUnavailable, "runtime_source_bound_reached" if names.size > 10_000
        end
        names.sort.map { |name| yield name, read(File.join(folder, name)) }
      end

      def execution(id)
        return nil unless /\Aworkflow-run_[0-9A-HJKMNP-TV-Z]{26}\z/.match?(id.to_s)
        path = File.join(@root, "executions", "#{id}.json")
        check_runtime(path)
        read(path) if File.exist?(path)
      end

      def notifications
        path = File.join(@root, "notifications.jsonl")
        check_runtime(path)
        raise KnowledgeOrchestration::InventoryUnavailable, "notification_history_unavailable" unless File.exist?(path)
        read(path)
      end

      private

      def check_runtime(path)
        relative = path.delete_prefix(@vault + File::SEPARATOR)
        current = @vault
        relative.split(File::SEPARATOR).each do |component|
          current = File.join(current, component)
          raise KnowledgeOrchestration::InventoryUnavailable, "runtime_storage_unreadable" if File.symlink?(current)
        end
      end

      def read(path, configuration: false, maximum: 1_048_576)
        check_runtime(path) unless configuration
        stat = File.lstat(path)
        real = File.realpath(path)
        forbidden = configuration ? real == @vault || real.start_with?(@vault + File::SEPARATOR) : !real.start_with?(@root + File::SEPARATOR)
        if !stat.file? || stat.symlink? || forbidden || (configuration && (stat.uid != Process.uid || (stat.mode & 0o077) != 0))
          raise KnowledgeOrchestration::InventoryUnavailable, configuration ? "schedule_configuration_invalid" : "runtime_storage_unreadable"
        end
        flags = File::RDONLY | (defined?(File::NOFOLLOW) ? File::NOFOLLOW : 0)
        content = File.open(path, flags) { |file| file.read(maximum + 1) || "" }
        @bytes += content.bytesize
        if content.bytesize > maximum || @bytes > 16 * 1024 * 1024
          raise KnowledgeOrchestration::InventoryUnavailable, "runtime_source_bound_reached"
        end
        content
      rescue SystemCallError, IOError
        raise KnowledgeOrchestration::InventoryUnavailable, configuration ? "schedule_configuration_unavailable" : "runtime_storage_unreadable"
      end
    end

    StorageGate.guard(InventoryFiles, %i[jobs execution notifications], :@vault)
  end
end
