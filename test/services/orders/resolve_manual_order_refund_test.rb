# frozen_string_literal: true

require "test_helper"

module Orders
  class ResolveManualOrderRefundTest < ActiveSupport::TestCase
    include Commercial::GovernanceTestHelpers
    include Events::CancellationTestHelpers
    include BoxOffice::SalesTestHelpers

    setup do
      assert defined?(BoxOffice::Sales::Create), "box-office sale command is not implemented yet"
      assert defined?(Orders::ResolveManualOrderRefund), "manual order refund resolver is not implemented yet"
      @event = events_events(:ready_listing)
      setup_box_office_sale_context
      @actor = core_users(:super_admin)
      sale = box_office_sale(
        tender: { type: "cash", tendered_minor: 1_000 },
        key: "cash-refund-resolution-#{SecureRandom.hex(4)}"
      )
      assert_predicate sale, :success?, sale.error&.message
      @manual_tender = sale.value.manual_tender
      cancellation = initiate_cancellation
      prepared = Events::Cancellation::PrepareBatch.call(cancellation:)
      assert_predicate prepared, :success?, prepared.error&.message
      processed = Events::Cancellation::ProcessManualTender.call(cancellation:)
      assert_predicate processed, :success?, processed.error&.message
      @cancellation = cancellation
      @refund = Orders::Refund.find_by!(manual_tender: @manual_tender, event_cancellation: cancellation)
    end

    test "manual cash refund requires exact amount and currency before resolution" do
      result = ResolveManualOrderRefund.call(
        refund: @refund,
        actor: @actor,
        amount_minor: @refund.amount_minor - 1,
        currency: "ETB",
        reason: "Cash returned to original buyer",
        evidence_reference: "CASH-RETURN-1001",
        idempotency_key: "manual-cash-refund-wrong-amount"
      )

      assert_predicate result, :failure?
      assert_equal "manual_refund_amount_mismatch", result.error.code
      assert_equal "manual_review", @refund.reload.status
      assert_equal "processing", @cancellation.reload.status
    end

    test "manual resolution records evidence and completes cancellation only after refund" do
      subject = -> do
        ResolveManualOrderRefund.call(
          refund: @refund,
          actor: @actor,
          amount_minor: @refund.amount_minor,
          currency: @refund.currency,
          reason: "Cash returned to original buyer",
          evidence_reference: "CASH-RETURN-1002",
          idempotency_key: "manual-cash-refund-resolved"
        )
      end

      assert_idempotent(subject, counter: -> { Finance::LedgerEntry.where(refund: @refund, type: "refund").count })
      assert_equal "succeeded", @refund.reload.status
      assert_equal @actor.id, @refund.manual_resolved_by_id
      assert_equal "CASH-RETURN-1002", @refund.manual_evidence_reference
      snapshot = Events::EventCancellationManualTender.find_by!(
        event_cancellation: @cancellation, manual_tender: @manual_tender
      )
      assert_equal "resolved", snapshot.status
      assert_equal "completed", @cancellation.reload.status
      assert_equal 1, Finance::LedgerEntry.where(refund: @refund, type: "refund").count
    end
  end
end
