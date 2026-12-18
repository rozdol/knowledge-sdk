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
      @inputs = KnowledgeSDK::Runtime::InventoryFiles.new(vault_root: vault_root)
      @schedule_path = schedule_path
      @execution_timezone, @local_time = execution_timezone, local_time
    end

    def schedules
      raise InventoryUnavailable, "schedule_configuration_unavailable" unless @schedule_path
      content = @inputs.schedule(@schedule_path)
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
      @inputs.jobs do |name, bytes|
        data = JSON.parse(bytes)
        raise InventoryUnavailable, "runtime_storage_invalid" unless data.is_a?(Hash) && name == "#{data['job_id']}.json"
        data
      end
    rescue JSON::ParserError
      raise InventoryUnavailable, "runtime_storage_invalid"
    end

    def execution(id)
      raw = @inputs.execution(id)
      return nil unless raw
      value = JSON.parse(raw)
      value if value.is_a?(Hash) && value["execution_id"] == id
    rescue JSON::ParserError
      raise InventoryUnavailable, "runtime_storage_invalid"
    end

    def notifications
      lines = @inputs.notifications.lines.reject { |line| line.strip.empty? }
      raise InventoryUnavailable, "runtime_source_bound_reached" if lines.length > 10_000
      lines.map do |line|
        item = JSON.parse(line)
        raise InventoryUnavailable, "runtime_storage_invalid" unless item.is_a?(Hash)
        item
      end
    rescue JSON::ParserError
      raise InventoryUnavailable, "runtime_storage_invalid"
    end
  end
end
