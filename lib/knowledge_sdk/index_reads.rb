# frozen_string_literal: true

module KnowledgeSDK
  # Only pure read computations belong inside run. Never replay a transport,
  # policy decision, proposal, Intent, delivery or audit writer.
  module IndexReads
    SCENARIOS = %w[capture typed_capture identity entity neighbors relations].freeze
    LOCK = Mutex.new
    COUNTS = Hash.new(0)
    private_constant :LOCK, :COUNTS

    module_function

    def metrics
      LOCK.synchronize { COUNTS.dup.freeze }
    end

    def reset_metrics!
      LOCK.synchronize { COUNTS.clear }
      nil
    end

    def count(scenario, outcome)
      LOCK.synchronize { COUNTS["#{scenario}.#{outcome}"] += 1 }
    end
    private_class_method :count

    def settings(root)
      path = Pathname.new(KnowledgeSDK.config_path).expand_path
      return {} unless path.file?
      real = Pathname.new(root).realpath
      return {} if path.realpath.ascend.include?(real)
      config = KnowledgeSDK.configuration
      binding = config.graph_reads[real.to_s]
      return {} unless binding.is_a?(Hash)
      db = KnowledgeSDK.dataset_path(real)
      return {} unless binding["dataset_db"] == (db.exist? ? db.realpath : db).to_s
      binding
    rescue ConfigurationError, SystemCallError, TypeError, ArgumentError
      {}
    end

    def mode(root, scenario)
      selected = settings(root)[scenario.to_s]
      %w[shadow indexed].include?(selected) ? selected : "legacy"
    end

    def generation
      Thread.current[:kg_index_generation]
    end

    def run(root, scenario, compare: nil)
      raise ArgumentError unless SCENARIOS.include?(scenario.to_s)
      selected = mode(root, scenario)
      return yield(nil) if selected == "legacy"

      StorageGate.read(root) do
        prior = generation
        entered = false
        original_error = nil
        begin
          result = GraphIndex.new(vault_root: root).send(:with_snapshot) do |reader|
            entered = true
            Thread.current[:kg_index_generation] = reader.generation
            if selected == "shadow"
              begin
                original = yield(nil, :shadow)
              rescue StandardError => error
                original_error = error
                raise
              end
              begin
                trial = yield(reader)
                equal = compare ? compare.call(original, trial) : original == trial
                outcome = equal ? "match" : "mismatch"
              rescue StorageGate::Unavailable
                raise
              rescue StandardError
                outcome = "shadow_error"
              end
              [original, outcome]
            else
              [yield(reader), "indexed"]
            end
          end
          count(scenario, result.last)
          result.first
        rescue GraphIndex::Error => error
          raise original_error if original_error
          count(scenario, error.message == "stale" ? "stale" : "fallback")
          # A projection built before source drift may carry revoked grants.
          # Never reuse its request-local objects for a second read.
          raise Error, "source_changed_during_read" if entered && error.message == "stale"
          Thread.current[:kg_index_generation] = prior
          yield(nil, :fallback)
        ensure
          Thread.current[:kg_index_generation] = prior
        end
      end
    end
  end
end
