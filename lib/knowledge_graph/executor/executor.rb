# frozen_string_literal: true

module KnowledgeGraph
  class ExecutionContext
    attr_reader :intent, :transaction, :vault_root
    attr_accessor :result

    def initialize(intent:, transaction:, vault_root:)
      @intent = intent
      @transaction = transaction
      @vault_root = vault_root
      @result = nil
      @external_commit = false
      @deferred_operation = nil
    end

    def defer(&operation)
      raise TransactionError, "deferred operation must respond to call" unless operation
      raise TransactionError, "execution context already has a deferred operation" if @deferred_operation

      @deferred_operation = operation
      self
    end

    # Once another store has committed (or cannot confirm rollback), a local
    # file rollback no longer establishes that the entire Intent was undone.
    def mark_external_commit
      @external_commit = true
    end

    def external_commit?
      @external_commit
    end

    def deferred?
      !@deferred_operation.nil?
    end

    def execute_deferred(&prepare)
      raise TransactionError, "execution context has no deferred operation" unless @deferred_operation

      operation = @deferred_operation
      @deferred_operation = nil
      operation.call(&prepare)
    end
  end

  class Executor
    def initialize(vault_root:, dispatcher:, hooks:, validator: nil, transaction_factory: nil,
                   receipt_store:, audit_log:)
      @vault_root = vault_root
      @dispatcher = dispatcher
      @hooks = hooks
      @validator = validator || ->(_context) {}
      @transaction_factory = transaction_factory || ->(root) { Transaction.new(vault_root: root) }
      @receipt_store = receipt_store
      @audit_log = audit_log
    end

    # A submission retry needs consistent approval inputs before dispatch.
    # Only the configured P0 journal may reconcile an interrupted write.
    def recover_pending!
      pending = KnowledgeSDK::StorageGate.marker(@vault_root)
      return unless pending.exist? || pending.symlink?
      transaction = @transaction_factory.call(@vault_root)
      unless transaction.respond_to?(:with_file_recovery) && transaction.journaled?
        raise KnowledgeSDK::StorageGate::Unavailable
      end
      transaction.with_file_recovery(@audit_log) { true }
    end

    def execute(intent)
      started_at = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      transaction = @transaction_factory.call(@vault_root)
      result = if transaction.respond_to?(:with_file_recovery) && transaction.journaled?
                 notes = @validator.preview_notes if intent.instance_of?(CreateCapture) &&
                   transaction.instance_of?(Transaction) && @validator.instance_of?(ExternalValidator)
                 transaction.with_file_recovery(@audit_log) { execute_transaction(intent, transaction, started_at, notes) }
               else
                 KnowledgeSDK::StorageGate.read(@vault_root) do
                   raise TransactionError, "active Runtime requires P0 journal" if KnowledgeSDK::Runtime.persistent(@vault_root)
                   execute_transaction(intent, transaction, started_at)
                 end
               end
      # Index failure must never enter execute_transaction's rollback branch.
      KnowledgeSDK::GraphIndex.after_commit(@vault_root, result.changed_paths)
      result
    end

    # The built-in registration handler stages into its parent's write set.
    # No nested commit, success hook or audit is visible before SQL decides.
    def stage_registration(intent, transaction)
      unless transaction.operation? && intent.instance_of?(CreateEntity) && intent.entity_type == "dataset"
        raise TransactionError, "invalid staged registration"
      end
      context = ExecutionContext.new(intent: intent, transaction: transaction, vault_root: @vault_root)
      fingerprint = @receipt_store.fingerprint(intent)
      raise TransactionError, "registration receipt already exists" if @receipt_store.fetch(fingerprint)
      @hooks.emit(:before_execute, context)
      context.result = preliminary_result(intent, @dispatcher.dispatch(intent, context), transaction)
      @receipt_store.stage(transaction, fingerprint, intent, context.result)
      @hooks.emit(:after_execute, context)
      validate_before_commit(context)
      raise TransactionError, "deferred registration unsupported" if context.deferred?
      audit = @audit_log.prepare(intent: intent, fingerprint: fingerprint, result: context.result,
                                 rollback: false, duration_ms: 0)
      [with_audit_id(context.result, audit.fetch("id")), audit]
    end

    private

    def validate_before_commit(context, notes = nil)
      transaction = context.transaction
      revision = transaction.write_revision if transaction.respond_to?(:write_revision)
      notes ? @validator.call(context, preview: notes) : @validator.call(context)
      @hooks.emit(:before_commit, context)
      raise TransactionError, "write set changed after validation" if revision && transaction.write_revision != revision
    end

    def execute_transaction(intent, transaction, started_at, notes = nil)
      context = ExecutionContext.new(intent: intent, transaction: transaction, vault_root: @vault_root)
      fingerprint = @receipt_store.fingerprint(intent)
      deferred_receipt = false

      begin
        @hooks.emit(:before_execute, context)
        receipt = @receipt_store.fetch(fingerprint) do |raw|
          if transaction.respond_to?(:operation_session?) && transaction.operation_session?
            transaction.verify_operation_receipt!(intent, fingerprint, raw)
          end
        end
        if receipt
          context.result = receipt
        else
          value = @dispatcher.dispatch(intent, context)
          context.result = preliminary_result(intent, value, transaction)
          if context.deferred?
            deferred_receipt = true
          else
            @receipt_store.stage(transaction, fingerprint, intent, context.result)
          end
        end
        @hooks.emit(:after_execute, context)
        validate_before_commit(context, notes)
        if transaction.respond_to?(:bind_file_intent)
          transaction.bind_file_intent(fingerprint, context.deferred? || deferred_receipt)
        end
        if deferred_receipt && transaction.respond_to?(:operation?) && transaction.operation?
          raise TransactionError, "standard receipt store required" unless @receipt_store.instance_of?(ReceiptStore)
          transaction.run_operation(context) do
            context.result = preliminary_result(intent, context.execute_deferred, transaction)
            @receipt_store.stage(transaction, fingerprint, intent, context.result)
            transaction.stage_operation_audit(@audit_log.prepare(
              intent: intent, fingerprint: fingerprint, result: context.result,
              rollback: false, duration_ms: finalize_result(context.result, started_at).duration_ms
            ))
          end
        elsif deferred_receipt && transaction.respond_to?(:coordinated_insert?) && transaction.coordinated_insert?
          raise TransactionError, "standard receipt store required" unless @receipt_store.instance_of?(ReceiptStore)
          context.execute_deferred do |proof, result|
            context.result = result
            @receipt_store.stage(transaction, fingerprint, intent, result)
            audit = @audit_log.prepare(intent: intent, fingerprint: fingerprint, result: result,
                                       rollback: false, duration_ms: finalize_result(result, started_at).duration_ms)
            transaction.prepare_insert(proof, audit)
          end
        elsif deferred_receipt
          value = context.execute_deferred
          context.result = preliminary_result(intent, value, transaction)
          @receipt_store.stage(transaction, fingerprint, intent, context.result)
        end
        if !deferred_receipt && transaction.respond_to?(:journaled?) && transaction.journaled? &&
           !transaction.changed_paths.empty?
          transaction.stage_file_audit(@audit_log.prepare(
            intent: intent, fingerprint: fingerprint, result: context.result, rollback: false,
            duration_ms: finalize_result(context.result, started_at).duration_ms
          ))
        end
        transaction.commit
        @hooks.emit(:after_commit, context)
      rescue StandardError => error
        roll_back(context, transaction)
        audit_failure(intent, fingerprint, error, transaction, started_at, context.external_commit?)
        raise
      end

      result = finalize_result(context.result, started_at)
      return with_audit_id(result, transaction.prepared_audit_id) if transaction.respond_to?(:prepared_audit_id) && transaction.prepared_audit_id

      audit_id = @audit_log.record(
        intent: intent,
        fingerprint: fingerprint,
        result: result,
        rollback: false,
        duration_ms: result.duration_ms
      )
      with_audit_id(result, audit_id)
    end

    def preliminary_result(intent, value, transaction)
      if value.is_a?(Result)
        return Result.new(
          intent_type: value.intent_type,
          entity_ids: value.entity_ids,
          changed_paths: transaction.changed_paths,
          value: value.value,
          replayed: value.replayed
        )
      end

      Result.new(intent_type: intent.intent_type, changed_paths: transaction.changed_paths, value: value)
    end

    def finalize_result(result, started_at)
      elapsed = (Process.clock_gettime(Process::CLOCK_MONOTONIC) - started_at) * 1000
      Result.new(
        intent_type: result.intent_type,
        entity_ids: result.entity_ids,
        changed_paths: result.changed_paths,
        value: result.value,
        replayed: result.replayed,
        duration_ms: elapsed.round(3),
        audit_id: result.audit_id
      )
    end

    def with_audit_id(result, audit_id)
      Result.new(
        intent_type: result.intent_type,
        entity_ids: result.entity_ids,
        changed_paths: result.changed_paths,
        value: result.value,
        replayed: result.replayed,
        duration_ms: result.duration_ms,
        audit_id: audit_id
      )
    end

    def audit_failure(intent, fingerprint, error, transaction, started_at, external_commit)
      elapsed = (Process.clock_gettime(Process::CLOCK_MONOTONIC) - started_at) * 1000
      @audit_log.record(
        intent: intent,
        fingerprint: fingerprint,
        error: error,
        rollback: !external_commit && transaction.state == :rolled_back,
        duration_ms: elapsed.round(3)
      )
    rescue AuditError => audit_error
      raise AuditError, "#{error.class}: #{error.message}; audit failed: #{audit_error.message}"
    end

    def roll_back(context, transaction)
      return unless transaction && transaction.state == :open

      @hooks.emit(:before_rollback, context)
      transaction.rollback
      @hooks.emit(:after_rollback, context)
    end
  end
end
