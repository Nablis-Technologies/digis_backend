# frozen_string_literal: true

require "test_helper"

module Ticketing
  class CancelPaidCashPackageTest < ActiveSupport::TestCase
    include Commercial::GovernanceTestHelpers
    include BoxOffice::SalesTestHelpers

    setup do
      setup_box_office_sale_context
      sale = box_office_sale(
        tender: { type: "cash", tendered_minor: 1_000 },
        key: "cancel-paid-cash-#{SecureRandom.hex(4)}"
      )
      assert_predicate sale, :success?, sale.error&.message
      @order = sale.value.order
      @item = @order.order_items.sole
      @tender = sale.value.manual_tender
      @ticket = issue_walk_up_ticket
    end

    test "organizer cancellation creates a manual-review refund for a cash ticket" do
      result = CancelPaidPackage.call(
        ticket: @ticket, actor: @actor, idempotency_key: "cancel-cash-ticket-create"
      )

      assert_predicate result, :success?, result.error&.message
      assert_equal "manual_review", result.value.status
      assert_equal @tender.id, result.value.manual_tender_id
      assert_nil result.value.payment_id
      assert @ticket.reload.package_suspended?
      assert_empty Orders::Payment.where(order: @order)
    end

    test "successful manual cash refund finalizes the suspended ticket package" do
      suspension = Ticketing::Suspensions::Open.call(
        ticket: @ticket,
        actor: @actor,
        reason_code: "organizer_cancellation",
        review_deadline_at: 30.days.from_now,
        idempotency_key: "cash-ticket-suspension-#{SecureRandom.hex(4)}"
      )
      assert_predicate suspension, :success?, suspension.error&.message
      refund_result = Orders::CreateItemRefund.call(
        manual_tender: @tender,
        order_item: @item,
        ticket: @ticket,
        quantity: 1,
        reason_code: "organizer_ticket_cancellation",
        idempotency_key: "cash-ticket-refund-#{SecureRandom.hex(4)}"
      )
      assert_predicate refund_result, :success?, refund_result.error&.message
      refund = refund_result.value
      resolved = Orders::ResolveManualOrderRefund.call(
        refund:,
        actor: @actor,
        amount_minor: refund.amount_minor,
        currency: refund.currency,
        reason: "Cash returned to original buyer",
        evidence_reference: "CASH-RETURN-7001",
        idempotency_key: "cash-ticket-refund-resolution"
      )
      assert_predicate resolved, :success?, resolved.error&.message

      result = CancelPaidPackage.call(ticket: @ticket, refund:)

      assert_predicate result, :success?, result.error&.message
      assert_equal "refunded", @ticket.reload.status
      assert @ticket.package_dead?
      assert_equal "revoked", @ticket.current_credential_generation.reload.status
      assert_equal "cancelled_refunded", @ticket.ticket_suspensions.order(:created_at).last.status
    end

    private

    def issue_walk_up_ticket
      outbox = Core::OutboxEvent.find_by!(
        event_type: "orders.payment.fulfilled", aggregate_id: @order.id
      )
      result = Ticketing::OutboxHandlers::OrderFulfilled.call(event: outbox)
      raise result.error if result.failure?

      Ticketing::Ticket.find_by!(order_item_id: @item.id, unit_number: 1)
    end
  end
end
