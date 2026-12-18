# frozen_string_literal: true

require "json"
require "pathname"

module KnowledgeExtraction
  # Shared format/ID validation; this module has no writer or approval operation.
  module ProposalReadOperations
    def load(proposal_id)
      raw = @runtime.proposal("proposals", safe_id(proposal_id, "proposal"))
      raise ProposalNotFound, "proposal not found: #{proposal_id}" unless raw
      JSON.parse(raw)
    rescue JSON::ParserError => error
      raise PlanningFailure, "stored proposal is invalid JSON: #{error.message}"
    end

    def submissions
      @runtime.submissions.map do |raw|
        JSON.parse(raw)
      rescue JSON::ParserError => error
        raise ApprovalSubmissionFailure, "submission receipt is invalid: #{error.message}"
      end.freeze
    end

    def approval(proposal_id)
      raw = @runtime.proposal("approvals", safe_id(proposal_id, "proposal"))
      JSON.parse(raw) if raw
    rescue JSON::ParserError => error
      raise ApprovalSubmissionFailure, "approval receipt is invalid: #{error.message}"
    end

    private

    def safe_id(value, label)
      string = value.to_s
      unless string.match?(/\A[a-z][a-z0-9-]*_[0-9A-HJKMNP-TV-Z]{26}\z/)
        raise PlanningFailure, "invalid #{label} ID"
      end

      string
    end
  end

  class ProposalReader
    include ProposalReadOperations

    def initialize(vault_root:, runtime: nil)
      @runtime = KnowledgeSDK::Runtime.reader(vault_root, runtime)
    end
  end
end
