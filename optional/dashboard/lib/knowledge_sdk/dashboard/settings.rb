# frozen_string_literal: true

module KnowledgeSDK
  module Dashboard
    class Settings
      PERMISSIONS = %w[graph:read capture:read intelligence:read graph:private graph:restricted
                       capture:restricted dataset:read dataset:restricted finance:read finance:restricted
                       activity:read health:read orchestration:read notification:read].freeze
      attr_reader :indexed_config, :vault, :timezone, :secret_digest, :port, :permissions, :display_label, :dataset_path, :schedule_config, :execution_timezone

      def initialize(vault:, timezone:, secret_file:, port: 8765, settings_file: nil,
                     config_path: KnowledgeSDK.config_path, dataset_path: nil)
        raise ConfigurationError, "dashboard requires --vault" if vault.to_s.empty?
        configuration = Configuration.new(path: config_path)
        registry = VaultRegistry.new(configuration: configuration)
        @vault = VaultLocator.new(registry: registry).resolve(explicit: vault).path.to_s.freeze
        TZInfo::DataSource.set(:ruby)
        @timezone = TZInfo::Timezone.get(timezone.to_s).identifier.freeze
        @port = Integer(port)
        raise ConfigurationError, "dashboard port must be 1024-65535" unless @port.between?(1024, 65535)
        secret = operator_file(secret_file).strip
        unless secret.match?(/\A[A-Za-z0-9_-]{43,128}\z/)
          raise ConfigurationError, "secret must encode at least 32 random bytes as base64url"
        end
        @secret_digest = Digest::SHA256.digest(secret).freeze
        values = settings_file ? JSON.parse(operator_file(settings_file)) : {}
        keys = %w[version permissions display_label schedule_config execution_timezone graph_reads]
        unless values.is_a?(Hash) && (values.keys - keys).empty? && values.fetch("version", 1) == 1
          raise ConfigurationError, "unsupported dashboard settings"
        end
        mode = values.fetch("graph_reads", "direct")
        raise ConfigurationError, "unsupported graph reads" unless %w[direct indexed].include?(mode)
        @indexed_config = File.expand_path(config_path).freeze if mode == "indexed"
        grants = values.fetch("permissions", %w[graph:read capture:read intelligence:read])
        unless grants.is_a?(Array) && (grants - PERMISSIONS).empty?
          raise ConfigurationError, "unsupported dashboard permissions"
        end
        @permissions = grants.uniq.freeze
        @display_label = values.fetch("display_label", "Knowledge dashboard")
        unless @display_label.is_a?(String) && @display_label.length.between?(1, 100)
          raise ConfigurationError, "invalid display label"
        end
        @display_label = @display_label.freeze
        @schedule_config = nil
        unless values["schedule_config"].nil? || values["schedule_config"].is_a?(String)
          raise ConfigurationError, "invalid schedule configuration"
        end
        unless values["execution_timezone"].nil? || (values["execution_timezone"].is_a?(String) && values["execution_timezone"].length.between?(1, 100))
          raise ConfigurationError, "invalid execution timezone"
        end
        @execution_timezone = values["execution_timezone"] && TZInfo::Timezone.get(values["execution_timezone"].to_s).identifier.freeze
        if values["schedule_config"]
          unless values["schedule_config"].is_a?(String) && values["schedule_config"].length.between?(1, 4000)
            raise ConfigurationError, "invalid schedule configuration"
          end
          @schedule_config = File.expand_path(values["schedule_config"]).freeze
          operator_file(@schedule_config, maximum: 65_536)
          definitions = KnowledgeOrchestration::Inventory.new(vault_root: @vault, schedule_path: @schedule_config).schedules
          if definitions.length > 1000 || definitions.map(&:id).uniq.length != definitions.length
            raise ConfigurationError, "invalid schedule configuration"
          end
        end
        configured = dataset_path || ENV["KG_DATASET_DB"] || configuration.dataset_db
        candidate = configured.to_s.empty? ? Pathname.new(KnowledgeSDK::DATASET_PATH) : Pathname.new(configured)
        @dataset_path = if candidate.absolute? || configured.to_s.start_with?("~")
                          candidate.expand_path.to_s
                        else
                          File.expand_path(candidate.to_s, @vault)
                        end.freeze
        freeze
      rescue TZInfo::InvalidTimezoneIdentifier, ArgumentError, TypeError, JSON::ParserError, KnowledgeOrchestration::InvalidSchedule, KnowledgeOrchestration::InventoryUnavailable, NoMethodError
        raise ConfigurationError, "invalid dashboard configuration"
      end

      def origin
        "http://127.0.0.1:#{port}"
      end

      def reader(graph_snapshot: nil)
        StructuredDataset::Reader.new(vault_root: vault, database_path: dataset_path, graph_snapshot: graph_snapshot)
      end

      def operational_reader
        zone = execution_timezone && TZInfo::Timezone.get(execution_timezone)
        KnowledgeOrchestration::Inventory.new(vault_root: vault, schedule_path: schedule_config,
          execution_timezone: execution_timezone, local_time: zone && ->(time) { zone.to_local(time.getutc) })
      end

      private

      def operator_file(path, maximum: 16_384)
        filename = File.expand_path(path.to_s)
        stat = File.lstat(filename)
        real = File.realpath(filename)
        if !stat.file? || stat.symlink? || stat.uid != Process.uid || (stat.mode & 0o077) != 0 ||
           real == vault || real.start_with?(vault + File::SEPARATOR) || stat.size > maximum
          raise ConfigurationError, "operator file must be owner-only, regular and outside the Vault"
        end
        File.read(filename)
      rescue SystemCallError
        raise ConfigurationError, "operator file is unavailable"
      end
    end
  end
end
