# frozen_string_literal: true

module KnowledgeOrchestration
  class InventoryUnavailable < Error
    attr_reader :code
    def initialize(code)
      @code = code
      super(code)
    end
  end

  # Noncreating, bounded access to preexisting runtime artifacts. No runner/store
  # writer is constructed. Configuration is supplied only by a trusted caller.
  class Inventory
    attr_reader :execution_timezone, :local_time

    def initialize(vault_root:, schedule_path: nil, execution_timezone: nil, local_time: nil)
      @vault = File.realpath(vault_root)
      @root = File.join(@vault, EventStore::RUNTIME)
      @schedule_path = schedule_path
      @execution_timezone, @local_time = execution_timezone, local_time
      @bytes = 0
    end

    def schedules
      raise InventoryUnavailable, "schedule_configuration_unavailable" unless @schedule_path
      content = read(@schedule_path, configuration: true, maximum: 65_536)
      shape = YAML.safe_load(content, aliases: false)
      allowed = %w[id cron event_type workflow payload enabled description]
      unless shape.is_a?(Hash) && (shape.keys - %w[schema_version schedules]).empty? && shape["schedules"].is_a?(Array) &&
             shape["schedules"].all? { |item| item.is_a?(Hash) && (item.keys - allowed).empty? }
        raise InventoryUnavailable, "schedule_configuration_invalid"
      end
      definitions = ScheduleLoader.new.parse(content)
      if definitions.length > 1000 || definitions.map(&:id).uniq.length != definitions.length
        raise InventoryUnavailable, "schedule_configuration_invalid"
      end
      definitions
    rescue InvalidSchedule, Psych::Exception, ArgumentError, TypeError, NoMethodError
      raise InventoryUnavailable, "schedule_configuration_invalid"
    end

    def jobs
      folder = File.join(@root, "jobs")
      check_runtime(folder)
      raise InventoryUnavailable, "job_history_unavailable" unless File.directory?(folder)
      paths = Dir.glob(File.join(folder, "workflow-job_*.json")).sort
      raise InventoryUnavailable, "runtime_source_bound_reached" if paths.length > 10_000
      paths.map do |path|
        data = JSON.parse(read(path))
        raise InventoryUnavailable, "runtime_storage_invalid" unless data.is_a?(Hash) && File.basename(path) == "#{data['job_id']}.json"
        data
      end
    rescue JSON::ParserError
      raise InventoryUnavailable, "runtime_storage_invalid"
    end

    def execution(id)
      return nil unless id.to_s.match?(/\Aworkflow-run_[0-9A-HJKMNP-TV-Z]{26}\z/)
      path = File.join(@root, "executions", "#{id}.json")
      check_runtime(path)
      return nil unless File.exist?(path)
      value = JSON.parse(read(path))
      value if value.is_a?(Hash) && value["execution_id"] == id
    rescue JSON::ParserError
      raise InventoryUnavailable, "runtime_storage_invalid"
    end

    def notifications
      path = File.join(@root, "notifications.jsonl")
      check_runtime(path)
      raise InventoryUnavailable, "notification_history_unavailable" unless File.exist?(path)
      lines = read(path).lines.reject { |line| line.strip.empty? }
      raise InventoryUnavailable, "runtime_source_bound_reached" if lines.length > 10_000
      lines.map do |line|
        item = JSON.parse(line)
        raise InventoryUnavailable, "runtime_storage_invalid" unless item.is_a?(Hash)
        item
      end
    rescue JSON::ParserError
      raise InventoryUnavailable, "runtime_storage_invalid"
    end

    private

    def check_runtime(path)
      relative = path.delete_prefix(@vault + File::SEPARATOR)
      current = @vault
      relative.split(File::SEPARATOR).each do |component|
        current = File.join(current, component)
        raise InventoryUnavailable, "runtime_storage_unreadable" if File.symlink?(current)
      end
    end

    def read(path, configuration: false, maximum: 1_048_576)
      check_runtime(path) unless configuration
      stat = File.lstat(path)
      real = File.realpath(path)
      forbidden = configuration ? real == @vault || real.start_with?(@vault + File::SEPARATOR) : !real.start_with?(@root + File::SEPARATOR)
      if !stat.file? || stat.symlink? || forbidden || (configuration && (stat.uid != Process.uid || (stat.mode & 0o077) != 0))
        raise InventoryUnavailable, configuration ? "schedule_configuration_invalid" : "runtime_storage_unreadable"
      end
      flags = File::RDONLY | (defined?(File::NOFOLLOW) ? File::NOFOLLOW : 0)
      content = File.open(path, flags) { |file| file.read(maximum + 1) || "" }
      @bytes += content.bytesize
      if content.bytesize > maximum || @bytes > 16 * 1024 * 1024
        raise InventoryUnavailable, "runtime_source_bound_reached"
      end
      content
    rescue SystemCallError, IOError
      raise InventoryUnavailable, configuration ? "schedule_configuration_unavailable" : "runtime_storage_unreadable"
    end
  end
end
