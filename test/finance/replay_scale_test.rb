# frozen_string_literal: true
require_relative "test_support"

class FinanceReplayScaleTest < Minitest::Test
  include FinanceTestSupport
  def test_many_openings_then_full_close_can_change_direction_without_losing_fifo_or_opposite_guard
    with_finance do
      catalog = service.catalog.snapshot
      rows = lambda do |specs|
        specs.each_with_index.map do |values, index|
          values = event(values.fetch(:operation), date: "2026-01-01", quantity: values.fetch(:quantity), price: "2",
            external_event_id: "SYNTH-SCALE-#{index}", metadata: { "asset_contract_digest" => catalog.contract_digest(ASSET) })
          KnowledgeFinance::Rows.decoded(KnowledgeFinance::Schemas.events,
            KnowledgeFinance::Rows.event(values, source: "synthetic-scale", booked_at: NOW.iso8601, index: index))
        end
      end
      openings = Array.new(1000) { { operation: "BUY", quantity: "1" } }
      projection = KnowledgeFinance::Projection.new(events: rows.call(openings), catalog: catalog)
      assert_equal "1000.0", projection.positions.first.fetch("quantity")
      assert_equal "2000.0", projection.positions.first.fetch("cost_basis")
      assert_equal 1000, projection.positions.first.fetch("lots").length
      assert_raises(KnowledgeFinance::InvalidFinance) do
        KnowledgeFinance::Projection.new(events: rows.call(openings + [{ operation: "OPEN_SHORT", quantity: "1" }]), catalog: catalog)
      end
      transitions = [{ operation: "SELL", quantity: "1000" }, { operation: "OPEN_SHORT", quantity: "2" },
        { operation: "CLOSE_SHORT", quantity: "2" }, { operation: "BUY", quantity: "3" }]
      final = KnowledgeFinance::Projection.new(events: rows.call(openings + transitions), catalog: catalog)
      assert_equal "3.0", final.positions.first.fetch("quantity")
      assert_equal "6.0", final.positions.first.fetch("cost_basis")
      assert_equal 1, final.positions.first.fetch("lots").length
    end
  end
end
