# frozen_string_literal: true

require "date"

module AgentPlatform
  class Services
    attr_reader :indexed_config, :vault_root, :run_id, :actor_id, :clock, :event_bus

    def initialize(vault_root:, run_id:, actor_id: nil, clock: nil, event_bus: nil,
                   notification_store: nil, dataset_engine_factory: nil, read_only: false, operational_reader_factory: nil, read_source_cache: false, indexed_config: nil)
      @vault_root = File.expand_path(vault_root.to_s).freeze
      @run_id = run_id.to_s.freeze
      @actor_id = actor_id && actor_id.to_s.freeze
      @clock = clock || -> { Time.now }
      @event_bus = event_bus
      @notification_store = notification_store
      @dataset_engine_factory = dataset_engine_factory
      @operational_reader_factory = operational_reader_factory
      raise ArgumentError, "indexed reads require read-only services" if indexed_config && !read_only
      @indexed_config = indexed_config
      if indexed_config
        @index_flights = {}
        @flight_mutex = Mutex.new
      end
      @read_only = read_only
      @read_scope_key = "agent_platform_read_scope_#{object_id}".to_sym
      raise ArgumentError, "input caching requires read-only services" if read_source_cache && !read_only
      @read_source_cache = read_source_cache ? ReadSourceCache.new(vault_root: @vault_root) : nil
      raise ArgumentError, "read-only services require a Dataset reader factory" if read_only && !dataset_engine_factory
    end

    # Explicit transport scope, never a cross-request result cache. Each typed
    # read still opens a fresh Dataset transaction and verifies its input hash.
    def with_read_scope
      return yield unless @read_only
      return yield if Thread.current[@read_scope_key]
      Thread.current[@read_scope_key] = {}
      begin
        yield
      ensure
        Thread.current[@read_scope_key] = nil
      end
    end

    def reuse_read_input(context, input_key)
      cache = Thread.current[@read_scope_key]
      return yield unless cache
      agent = context.agent
      authority = Value.canonical_json([agent.id, agent.permissions, agent.roles, agent.attributes, context.manifest.digest])
      key = [authority, input_key]
      return cache.fetch(key) if cache.key?(key)
      value = yield
      cache[key] = value if cache.length < 16
      value
    end

    # Coalesce only overlapping source observations on this host. There is
    # no completed cache. Projection and policy are always caller-local.
    def indexed_input(context, operation, arguments)
      key = [:dashboard, operation, arguments["entity_id"], arguments["depth"]]
      reuse_read_input(context, key) do
        observe_index(key) do
          KnowledgeSDK::GraphIndex.send(:dashboard_input, vault_root, indexed_config, operation, arguments, @read_source_cache)
        end
      end
    end

    def verify_index(input)
      observe_index(input) { input.verify! }
    end

    def observe_index(key)
      owner = false
      flight = nil
      begin
        @flight_mutex.synchronize do
          flight = @index_flights[key]
          if flight
            flight[:ready].wait(@flight_mutex) until flight[:done]
            raise KnowledgeSDK::GraphIndex::Error unless flight[:success]
            return flight[:value]
          end
          flight = { ready: ConditionVariable.new }
          owner = true
          @index_flights[key] = flight
        end
        flight[:value] = yield
        flight[:success] = true
        flight[:value]
      ensure
        if owner
          @flight_mutex.synchronize do
            @index_flights.delete(key)
            flight[:done] = true
            flight[:ready].broadcast
          end
        end
      end
    end
    private :observe_index

    def graph_reader(context)
      context.memoize(:graph_reader) { KnowledgeGraph::GraphReader.new(vault_root: vault_root) }
    end

    def snapshot(context)
      context.memoize(:graph_snapshot) { @read_source_cache ? @read_source_cache.graph(version: read_source_version(context)) : KnowledgeIntelligence::GraphSnapshot.load(vault_root: vault_root) }
    end

    def read_source_version(context)
      @read_source_cache && context.memoize(:read_source_version) { @read_source_cache.version }
    end

    # Bump when projection policy changes independently of the manifest.
    PROJECTION_POLICY = 1

    def visible_snapshot(context, source, tag: "graph")
      return yield unless @read_source_cache
      agent = context.agent
      key = Digest::SHA256.hexdigest(Value.canonical_json([
        @vault_root, KnowledgeSDK::IndexReads.generation, read_source_version(context).signature, tag, source.digest,
        agent.id, agent.permissions, agent.roles, agent.attributes, PROJECTION_POLICY, context.manifest.digest,
        context.request.arguments, context.request.arguments["as_of"] || @clock.call.to_date.iso8601
      ]))
      @read_source_cache.projection(key) { yield }
    end

    def clear_read_sources
      @read_source_cache.clear if @read_source_cache
    end

    def proposal_store(context = nil)
      refuse_writer!
      return context.memoize(:proposal_store) { KnowledgeExtraction::ProposalStore.new(vault_root: vault_root) } if context

      KnowledgeExtraction::ProposalStore.new(vault_root: vault_root)
    end

    def analysis(context, names: nil, analyzer_config: {}, as_of: nil)
      date = parse_date(as_of)
      key = ["analysis", Array(names).map(&:to_s).sort, Value.canonical_json(analyzer_config), date.iso8601]
      context.memoize(key) do
        KnowledgeIntelligence::AnalysisEngine.new(
          snapshot: snapshot(context), analyzers: KnowledgeIntelligence::DefaultAnalyzers.build,
          as_of: date, analyzer_config: symbolize_keys(analyzer_config)
        ).run(names: names)
      end
    end

    def feature_engine(context, as_of: nil)
      date = parse_date(as_of)
      context.memoize(["features", date.iso8601]) do
        KnowledgeIntelligence::FeatureEngine.new(
          snapshot: snapshot(context), registry: KnowledgeIntelligence::DefaultFeatures.registry,
          as_of: date
        )
      end
    end

    def planning(context, goal:, as_of: nil)
      date = parse_date(as_of)
      key = ["planning", KnowledgePlanning::Stable.json(goal.planning_signature), date.iso8601]
      context.memoize(key) do
        KnowledgePlanning::Engine.new(
          snapshot: snapshot(context), as_of: date,
          dataset_provider: StructuredDataset::PlanningAdapter.new(engine: dataset_engine(context), clock: @clock)
        ).plan(goal)
      end
    end

    def extraction_pipeline(context)
      context.memoize(:extraction_pipeline) do
        reader = graph_reader(context)
        provider = KnowledgeExtraction::DeterministicExtractionProvider.new
        configuration = KnowledgeExtraction::Configuration.new(
          provider_name: provider.name, allowed_entity_types: reader.entity_types,
          allowed_predicates: reader.predicates, external_provider_enabled: false
        )
        KnowledgeExtraction::KnowledgeExtractionPipeline.new(
          graph_reader: reader, provider: provider, configuration: configuration,
          proposal_store: proposal_store(context)
        )
      end
    end

    def engine(context)
      refuse_writer!
      context.memoize(:engine) do
        engine = KnowledgeGraph::Engine.new(
          vault_root: vault_root, run_id: run_id, actor_id: actor_id, clock: @clock
        )
        if @event_bus
          KnowledgeOrchestration::EngineEventBridge.new(event_bus: @event_bus).attach(engine)
        end
        engine
      end
    end

    def dataset_engine(context)
      context.memoize(:dataset_engine) do
        @dataset_engine_factory ? (@dataset_engine_factory.respond_to?(:arity) && @dataset_engine_factory.arity == 1 ? @dataset_engine_factory.call(snapshot(context)) : @dataset_engine_factory.call) : StructuredDataset::Engine.new(
          vault_root: vault_root, run_id: run_id, actor_id: actor_id,
          event_bus: @event_bus, clock: @clock
        )
      end
    end

    def activity_reader(context)
      context.memoize(:activity_reader) do
        @read_only ? dataset_engine(context) : StructuredDataset::Reader.new(
          vault_root: vault_root, database_path: KnowledgeSDK.dataset_path(vault_root), clock: @clock
        )
      end
    end

    def dataset_proposal_builder(context)
      refuse_writer!
      context.memoize(:dataset_proposal_builder) do
        StructuredDataset::DatasetProposalBuilder.new(
          vault_root: vault_root, proposal_store: proposal_store(context),
          classifier: KnowledgeGraph::ChatIntentResolver.classifier,
          event_bus: @event_bus, clock: @clock
        )
      end
    end

    def capture_store(context)
      context.memoize(:capture_store) { @read_source_cache ? @read_source_cache.captures(version: read_source_version(context)) : KnowledgeCapture::Store.new(vault_root: vault_root) }
    end

    def capture_search(context)
      context.memoize(:capture_search) do
        KnowledgeCapture::Search.new(vault_root: vault_root, clock: @clock)
      end
    end

    def capture_proposal_builder(context)
      refuse_writer!
      context.memoize(:capture_proposal_builder) do
        KnowledgeCapture::CaptureProposalBuilder.new(
          vault_root: vault_root, proposal_store: proposal_store(context),
          event_bus: @event_bus, clock: @clock
        )
      end
    end

    def cross_analysis(context, question:, from: nil, to: nil, as_of: nil,
                       propose_recommendations: false)
      key = ["cross-analysis", question.to_s, from.to_s, to.to_s, as_of.to_s, !!propose_recommendations]
      context.memoize(key) do
        KnowledgeAnalysis::Engine.new(
          vault_root: vault_root, dataset_engine: dataset_engine(context),
          snapshot: snapshot(context), event_bus: @event_bus, clock: @clock
        ).analyze(
          question, from: from, to: to, as_of: as_of,
          propose_recommendations: propose_recommendations
        )
      end
    end

    def operational_reader(context)
      context.memoize(:operational_reader) do
        @operational_reader_factory ? @operational_reader_factory.call : KnowledgeOrchestration::Inventory.new(vault_root: vault_root)
      end
    end

    def notification_store
      raise ExecutionFailed, "notification service is unavailable" unless @notification_store

      @notification_store
    end

    def notification_store?
      !@notification_store.nil?
    end

    def visible_entity?(record, agent)
      sensitivity = record.respond_to?(:sensitivity) ? record.sensitivity : record["sensitivity"]
      sensitivity != "restricted" || agent.permits?("graph:restricted")
    end

    def public_entity(record, agent)
      return nil unless record && visible_entity?(record, agent)

      if record.respond_to?(:attributes)
        value = {
          id: record.id, type: record.type, name: record.name, aliases: record.aliases,
          record_status: record.record_status, attributes: record.attributes
        }
        if agent.permits?("graph:private")
          value[:emails] = record.emails
          value[:phones] = record.phones
        end
      else
        value = {
          id: record.id, type: record.type, name: record.name,
          aliases: Array(record["aliases"]), record_status: record["record_status"]
        }
      end
      SecurityGuard.sanitize(value)
    end

    def public_evidence(evidence, context = nil)
      return nil if context && restricted_ids(context).include?(evidence.record_id)

      {
        evidence_id: evidence.evidence_id, record_id: evidence.record_id,
        field: evidence.field, role: evidence.role
      }.reject { |_key, value| value.nil? }
    end

    def visible_finding?(finding, context)
      (finding.entity_ids + finding.graph_path).none? { |id| restricted_ids(context).include?(id) } &&
        finding.evidence.none? { |item| restricted_ids(context).include?(item.record_id) }
    end

    def visible_findings(findings, context)
      Array(findings).select { |finding| visible_finding?(finding, context) }
    end

    def public_finding(finding, context = nil)
      return nil if context && !visible_finding?(finding, context)

      {
        finding_id: finding.finding_id, analyzer: finding.analyzer, kind: finding.kind,
        title: finding.title, entity_ids: finding.entity_ids, confidence: finding.confidence,
        evidence: finding.evidence.map { |item| public_evidence(item, context) }.compact,
        explanation: finding.explanation, severity: finding.severity,
        priority: finding.priority, tags: finding.tags, graph_path: finding.graph_path,
        features: context ? public_value(finding.features, context) || {} : SecurityGuard.sanitize(finding.features),
        details: context ? public_value(finding.details, context) || {} : SecurityGuard.sanitize(finding.details),
        proposal_ids: finding.intent_proposals.map(&:proposal_id)
      }
    end

    def public_analysis(run_result, context)
      {
        snapshot_digest: run_result.snapshot_digest, as_of: run_result.as_of,
        results: run_result.results.map do |result|
          {
            analyzer: result.analyzer, version: result.version,
            findings: visible_findings(result.findings, context).map { |finding| public_finding(finding, context) },
            metrics: public_value(result.metrics, context) || {}
          }
        end,
        feature_metrics: public_value(run_result.feature_metrics, context) || {}
      }
    end

    def public_report(report, context)
      sections = public_value(report.sections, context) || {}
      visible_count = sections.values.sum { |value| value.is_a?(Array) ? value.length : 0 }
      {
        name: report.name, as_of: report.as_of,
        summary: "#{visible_count} policy-visible digest items across #{sections.length} sections.",
        sections: sections, metrics: public_value(report.metrics, context) || {}
      }
    end

    def visible_plan?(ranked_plan, context)
      hidden = restricted_ids(context)
      plan = ranked_plan.plan
      entity_ids = Array(plan.metadata["entity_ids"]) + plan.steps.flat_map(&:entity_ids)
      evidence_ids = plan.evidence.map(&:record_id)
      intent_ids = nested_strings(plan.generated_intents).map do |value|
        snapshot(context).resolve_link(value)
      end.compact
      ((entity_ids + evidence_ids + intent_ids).map(&:to_s).uniq & hidden).empty?
    end

    def public_planning_result(result, context)
      payload = Value.mutable(result.to_h)
      visible = result.ranked_plans.select { |item| visible_plan?(item, context) }
      visible_ids = visible.map { |item| item.plan.plan_id }
      payload["ranked_plans"].select! do |item|
        visible_ids.include?(item.dig("scenario", "plan", "plan_id"))
      end
      approved_id = result.approved_plan && result.approved_plan.plan.plan_id
      payload["approved_plan"] = nil unless visible_ids.include?(approved_id)
      trace = payload.fetch("decision_trace")
      trace.fetch("candidate_generation")["candidate_plan_ids"] &= visible_ids
      trace["scenario_evaluation"].select! { |item| visible_ids.include?(item["plan_id"]) }
      decision = trace.fetch("decision")
      decision["pareto_plan_ids"] &= visible_ids
      decision["ranking"].select! { |item| visible_ids.include?(item["plan_id"]) }
      decision["chosen_plan_id"] = nil unless visible_ids.include?(decision["chosen_plan_id"])
      SecurityGuard.sanitize(public_value(payload, context) || {})
    end

    def public_value(value, context)
      hidden = restricted_ids(context)
      case value
      when Hash
        normalized = Value.mutable(value)
        direct_ids = %w[id record_id subject_id object_id introducer_id person_a_id person_b_id].map do |key|
          normalized[key]
        end.compact
        referenced = Array(normalized["entity_ids"]) + Array(normalized["graph_path"]) + direct_ids
        return nil unless (referenced & hidden).empty?

        normalized.each_with_object({}) do |(key, item), result|
          next if hidden.include?(key.to_s)

          public_item = public_value(item, context)
          result[key.to_s] = public_item unless public_item.nil? && !item.nil?
        end
      when Array
        value.map { |item| public_value(item, context) }.compact
      when String
        hidden.include?(value) ? nil : value
      else
        SecurityGuard.sanitize(value)
      end
    end

    def parse_date(value)
      return @clock.call.to_date if value.nil? || value.to_s.empty?
      return value if value.is_a?(Date)

      Date.iso8601(value.to_s)
    rescue ArgumentError
      raise InvalidArguments, "as_of must be an ISO 8601 date"
    end

    private

    def refuse_writer!
      raise PolicyDenied, "service is read-only" if @read_only
    end

    def restricted_ids(context)
      return [] if context.agent.permits?("graph:restricted")

      context.memoize(:restricted_entity_ids) do
        snapshot(context).records(active_only: false).select do |record|
          record["sensitivity"] == "restricted"
        end.map(&:id).freeze
      end
    end

    def symbolize_keys(value)
      value.each_with_object({}) { |(key, item), result| result[key.to_sym] = item }
    end

    def nested_strings(value)
      case value
      when Hash then value.flat_map { |key, item| [key.to_s] + nested_strings(item) }
      when Array then value.flat_map { |item| nested_strings(item) }
      when String then [value]
      else []
      end
    end
  end
end
